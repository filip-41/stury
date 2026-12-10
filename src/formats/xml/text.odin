// `simd` is unused when `kernel.NO_SIMD` is true, where runs use `exact`.
#+vet !unused-imports
package xml

import "base:intrinsics"
import "core:simd"
import "stury:lib/base/spell"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// The runs of characters the states read between markup: character data, an attribute value, a CDATA section, a
// comment and a processing instruction. A run is read to the byte that ends it, judging every character: the `Char`
// production, UTF-8, references, and the rule each kind of run has for its ending bytes. `run_span` reads 64-byte blocks and
// returns nil when it cannot vouch for the run. `exact` then reads it byte by byte and returns the fault.

// What a run is, which fixes the bytes that end it and the bytes it refuses.
@(private)
Mode :: enum u8 {
	Text, // character data: ends at `<`, takes references, refuses `]]>`
	Attr, // an attribute value: ends at its quote, takes references, refuses `<`
	Cdata, // a CDATA section: ends at `]]>`
	Comment, // a comment: ends at `-->`, refuses `--`
	Pi, // a processing instruction: ends at `?>`
}

@(private)
Run :: struct {
	// Where the run ends: the `<` of Text, the quote of Attr, the first byte of the closing `]]>`, `-->` or `?>`.
	q:      [^]u8,
	// Whether the run holds a byte that decoding changes: a reference, or a CR, a tab or an LF in an attribute value.
	decode: bool,
	kind:   tape.Fault_Kind,
	detail: Detail,
	// Whether the run refers to an entity the DTD declares, or one the HTML standard names, so its decode reads the DTD.
	dtd:    bool,
	// One past the index of the entity whose reference at `q` the walk descends into, 0 for none.
	entity: u32,
}

#assert(size_of(Run) == size_of(rawptr) + 8)

// Returns the length of the reference at `p`, where `p[0]` is `&`, or 0 with the fault. Only the five predefined entities
// and character references naming a `Char` are legal without a DTD.
@(private)
reference :: #force_inline proc "contextless" (p, end: [^]u8, xml_11 := false) -> (n: int, kind: tape.Fault_Kind, detail: Detail) #no_bounds_check {
	room := intrinsics.ptr_sub(end, p)
	if room >= 6 {
		switch p[1] {
		case 'a':
			if p[2] == 'm' && p[3] == 'p' && p[4] == ';' {
				return 5, .None, .None
			}
			if p[2] == 'p' && p[3] == 'o' && p[4] == 's' && p[5] == ';' {
				return 6, .None, .None
			}
		case 'l':
			if p[2] == 't' && p[3] == ';' {
				return 4, .None, .None
			}
		case 'g':
			if p[2] == 't' && p[3] == ';' {
				return 4, .None, .None
			}
		case 'q':
			if p[2] == 'u' && p[3] == 'o' && p[4] == 't' && p[5] == ';' {
				return 6, .None, .None
			}
		}
	}
	return reference_slow(p, end, xml_11)
}

@(private, cold)
reference_slow :: #force_no_inline proc "contextless" (p, end: [^]u8, xml_11 := false) -> (n: int, kind: tape.Fault_Kind, detail: Detail) #no_bounds_check {
	room := intrinsics.ptr_sub(end, p)
	if room < 2 {
		return 0, .Truncated, .None
	}
	if p[1] == '#' {
		q := p[2:]
		base := u32(10)
		if q < end && q[0] == 'x' {
			base = 16
			q = q[1:]
		}
		digits := q
		cp: u32
		for q < end {
			d := u32(spell.HEX_NIBBLE[q[0]])
			if d >= base {
				break
			}
			cp = min(cp * base + d, 0x11_0000)
			q = q[1:]
		}
		if q >= end {
			return 0, .Truncated, .None
		}
		if q == digits || q[0] != ';' {
			return 0, .Bad_Char, .Reference
		}
		if !char_legal(cp, xml_11) {
			return 0, .Bad_Char, .Char_Reference
		}
		return intrinsics.ptr_sub(q, p) + 1, .None, .None
	}
	q, fault := name_end(p[1:], end)
	switch fault {
	case .Truncated:
		return 0, .Truncated, .None
	case .Not_Name, .Bad_Utf8:
		return 0, .Bad_Char, .Reference
	case .None:
	}
	if q >= end {
		return 0, .Truncated, .None
	}
	if q[0] != ';' {
		return 0, .Bad_Char, .Reference
	}
	return intrinsics.ptr_sub(q, p) + 1, .Bad_Char, .Undeclared_Entity
}

// Whether `cp` is a `Char`: under XML 1.0 tab, LF, CR, U+0020..=U+D7FF, U+E000..=U+FFFD, U+10000..=U+10FFFF;
// under XML 1.1 any U+0001..=U+D7FF, U+E000..=U+FFFD, U+10000..=U+10FFFF (excluding U+0000 and noncharacters).
@(private)
char_legal :: #force_inline proc "contextless" (cp: u32, xml_11 := false) -> bool {
	if xml_11 {
		return 0x1 <= cp && cp <= 0xd7ff || 0xe000 <= cp && cp <= 0xfffd || 0x1_0000 <= cp && cp <= 0x10_ffff
	}
	return cp == 0x9 || cp == 0xa || cp == 0xd || 0x20 <= cp && cp <= 0xd7ff || 0xe000 <= cp && cp <= 0xfffd || 0x1_0000 <= cp && cp <= 0x10_ffff
}

// Whether the character at `p`, where `p[0]` is 0xEF, is U+FFFE or U+FFFF, the two noncharacters `Char` leaves out
// that UTF-8 allows. Bytes past `end` are not read.
@(private)
non_char :: #force_inline proc "contextless" (p, end: [^]u8) -> bool #no_bounds_check {
	return intrinsics.ptr_sub(end, p) >= 3 && p[1] == 0xbf && p[2] >= 0xbe
}

when !kernel.NO_SIMD {
	// The mask of the lanes of 16 bytes that end or interrupt a run of `mode`: its ending bytes, the bytes it steps over
	// with a check, and the control bytes it refuses. Tab and LF are no stop in text, CDATA, comments and instructions,
	// and CR is a stop in the first two so `exact` and `run_span` can mark the run for decoding.
	@(private)
	stops16 :: #force_inline proc "contextless" (v: #simd[16]u8, $M: Mode, $quote: u8) -> #simd[16]u8 {
		V :: #simd[16]u8
		ctl := simd.lanes_lt(v, V(0x20))
		when M == .Text {
			ctl = simd.bit_and_not(ctl, simd.bit_or(simd.lanes_eq(v, V(9)), simd.lanes_eq(v, V(10))))
			special := simd.bit_or(simd.bit_or(simd.lanes_eq(v, V('<')), simd.lanes_eq(v, V('&'))), simd.lanes_eq(v, V(']')))
		} else when M == .Attr {
			special := simd.bit_or(simd.bit_or(simd.lanes_eq(v, V(quote)), simd.lanes_eq(v, V('<'))), simd.lanes_eq(v, V('&')))
		} else when M == .Cdata {
			ctl = simd.bit_and_not(ctl, simd.bit_or(simd.lanes_eq(v, V(9)), simd.lanes_eq(v, V(10))))
			special := simd.lanes_eq(v, V(']'))
		} else when M == .Comment {
			ctl = simd.bit_and_not(ctl, simd.bit_or(simd.bit_or(simd.lanes_eq(v, V(9)), simd.lanes_eq(v, V(10))), simd.lanes_eq(v, V(13))))
			special := simd.lanes_eq(v, V('-'))
		} else {
			ctl = simd.bit_and_not(ctl, simd.bit_or(simd.bit_or(simd.lanes_eq(v, V(9)), simd.lanes_eq(v, V(10))), simd.lanes_eq(v, V(13))))
			special := simd.lanes_eq(v, V('?'))
		}
		return simd.bit_or(ctl, special)
	}

	@(private)
	stops_block :: #force_inline proc "contextless" (b: kernel.Block, $M: Mode, $quote: u8) -> kernel.Block {
		return {stops16(b[0], M, quote), stops16(b[1], M, quote), stops16(b[2], M, quote), stops16(b[3], M, quote)}
	}

	@(private = "file")
	text_ascii_stops16 :: #force_inline proc "contextless" (v: #simd[16]u8) -> #simd[16]u8 {
		V :: #simd[16]u8
		return simd.bit_or(
			simd.bit_or(simd.lanes_eq(v, V('<')), simd.lanes_eq(v, V('&'))),
			simd.bit_or(simd.lanes_eq(v, V(']')), kernel.control_or_high(v, false)),
		)
	}

	@(private = "file")
	attr_ascii_stops16 :: #force_inline proc "contextless" (v: #simd[16]u8, $quote: u8) -> #simd[16]u8 {
		V :: #simd[16]u8
		return simd.bit_or(
			simd.bit_or(simd.lanes_eq(v, V(quote)), simd.lanes_eq(v, V('<'))),
			simd.bit_or(simd.lanes_eq(v, V('&')), kernel.control_or_high(v, false)),
		)
	}
}

// Fast inline prefix scan for short printable-ASCII character data ending at `<` within 32 bytes.
// Always returns a pointer `q >= p` past bytes verified as plain ASCII text; when `done` is true, `q[0] == '<'`.
@(private, require_results)
text_short :: #force_inline proc "contextless" (p, end: [^]u8) -> (q: [^]u8, done: bool) #no_bounds_check {
	room := intrinsics.ptr_sub(end, p)
	when kernel.NO_SIMD {
		lim := min(room, 32)
		for k in 0 ..< lim {
			c := p[k]
			if c < 0x20 || c >= 0x80 || c == '<' || c == '&' || c == ']' {
				return p[k:], c == '<'
			}
		}
		return p[lim:], false
	} else {
		if room >= 32 {
			k := kernel.first_lane16(text_ascii_stops16(kernel.load16(p)))
			if k < 16 {
				return p[k:], p[k] == '<'
			}
			k2 := kernel.first_lane16(text_ascii_stops16(kernel.load16(p[16:])))
			if k2 < 16 {
				return p[16 + k2:], p[16 + k2] == '<'
			}
			return p[32:], false
		}
		if room >= 16 {
			k := kernel.first_lane16(text_ascii_stops16(kernel.load16(p)))
			if k < 16 {
				return p[k:], p[k] == '<'
			}
			return p[16:], false
		}
		return p, false
	}
}

// Fast inline prefix scan for short printable-ASCII attribute values ending at `quote` within 32 bytes.
// Always returns a pointer `q >= p` past bytes verified as plain ASCII attribute bytes; when `done` is true, `q[0] == quote`.
@(private, require_results)
attr_short :: #force_inline proc "contextless" (p, end: [^]u8, $quote: u8) -> (q: [^]u8, done: bool) #no_bounds_check {
	room := intrinsics.ptr_sub(end, p)
	when kernel.NO_SIMD {
		lim := min(room, 32)
		for k in 0 ..< lim {
			c := p[k]
			if c < 0x20 || c >= 0x80 || c == quote || c == '<' || c == '&' {
				return p[k:], c == quote
			}
		}
		return p[lim:], false
	} else {
		if room >= 32 {
			k := kernel.first_lane16(attr_ascii_stops16(kernel.load16(p), quote))
			if k < 16 {
				return p[k:], p[k] == quote
			}
			k2 := kernel.first_lane16(attr_ascii_stops16(kernel.load16(p[16:]), quote))
			if k2 < 16 {
				return p[16 + k2:], p[16 + k2] == quote
			}
			return p[32:], false
		}
		if room >= 16 {
			k := kernel.first_lane16(attr_ascii_stops16(kernel.load16(p), quote))
			if k < 16 {
				return p[k:], p[k] == quote
			}
			return p[16:], false
		}
		return p, false
	}
}

// Reads the run of `mode` that starts at `p`, with this CPU's block reader and then `exact` when that cannot vouch.
@(private)
run :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), p, end: [^]u8, $M: Mode, $quote: u8) -> Run {
	when !kernel.NO_SIMD {
		if intrinsics.expect(!w.xml_11, true) {
			q: [^]u8
			decode: bool
			when ODIN_ARCH == .amd64 {
				switch w.tier {
				case .V3:
					q, decode = span_v3(p, end, M, quote)
				case .V2:
					q, decode = span_v2(p, end, M, quote)
				}
			} else {
				q, decode = span_base(p, end, M, quote)
			}
			if q != nil {
				return {q = q, decode = decode}
			}
		}
	}
	return exact(p, end, M, quote, w.dtd, w.unread && !w.standalone, &w.tolerated, w.xml_11)
}

when !kernel.NO_SIMD {
	when ODIN_ARCH == .amd64 {
		@(private, enable_target_feature = kernel.FEATURES[.V2])
		span_v2 :: #force_no_inline proc "contextless" (p, end: [^]u8, $M: Mode, $quote: u8) -> ([^]u8, bool) {
			return run_span(.V2, p, end, M, quote)
		}
		@(private, enable_target_feature = kernel.FEATURES[.V3])
		span_v3 :: #force_no_inline proc "contextless" (p, end: [^]u8, $M: Mode, $quote: u8) -> ([^]u8, bool) {
			return run_span(.V3, p, end, M, quote)
		}
	} else {
		@(private)
		span_base :: #force_no_inline proc "contextless" (p, end: [^]u8, $M: Mode, $quote: u8) -> ([^]u8, bool) {
			return run_span(.Base, p, end, M, quote)
		}
	}

	// Reads a run 64 bytes at a time while every byte is one the run takes. Returns where it ends and whether it holds a
	// byte decoding changes, or nil when a byte needs `exact`: a refused byte, ill-formed UTF-8, U+FFFE or U+FFFF, a
	// reference that is not legal, or the text's end. UTF-8 state carries between blocks, and the stops of a block are
	// stepped over in its mask, so a block is loaded once.
	@(private)
	run_span :: #force_inline proc "contextless" ($T: kernel.Tier, p, end: [^]u8, $M: Mode, $quote: u8) -> (q: [^]u8, decode: bool) #no_bounds_check {
		bs := p
		skip: u64
		u: kernel.Utf8_State
		// Whether the last block had a byte past 0x7F. An ASCII block after one closes the UTF-8 state.
		high: bool
		for {
			live := u64(intrinsics.ptr_sub(end, bs))
			b: kernel.Block
			if live >= 64 {
				b = kernel.load(bs)
			} else if live > 0 {
				// Zeros past `live` are ASCII to the UTF-8 state and control stops, so `k >= live` ends the run.
				b = kernel.load_padded(bs[:live], 0)
			} else {
				return nil, false
			}
			ascii := kernel.is_ascii(b)
			if !ascii {
				if ef := kernel.pack(kernel.eq(b, 0xef)); ef != 0 {
					for m := ef; m != 0; m &= m - 1 {
						if non_char(bs[intrinsics.count_trailing_zeros(m):], end) {
							return nil, false
						}
					}
				}
			}
			sv := stops_block(b, M, quote)
			if skip == 0 && !kernel.any_lane(sv) {
				kernel.utf8_next(T, b, ascii, &u, &high)
				bs = bs[64:]
				continue
			}
			stop := kernel.pack(sv) & (max(u64) << skip)
			skip = 0
			for stop != 0 {
				k := intrinsics.count_trailing_zeros(stop)
				if k >= live {
					return nil, false
				}
				c := bs[k]
				n := u64(1)
				ends := false
				when M == .Text {
					switch c {
					case '<':
						ends = true
					case '&':
						r, kind, _ := reference(bs[k:], end)
						if kind != .None {
							return nil, false
						}
						decode = true
						n = u64(r)
					case ']':
						if k + 2 >= live {
							return nil, false
						}
						if bs[k + 1] == ']' && bs[k + 2] == '>' {
							return nil, false
						}
					case '\r':
						decode = true
					case:
						return nil, false
					}
				} else when M == .Attr {
					switch c {
					case quote:
						ends = true
					case '&':
						r, kind, _ := reference(bs[k:], end)
						if kind != .None {
							return nil, false
						}
						n = u64(r)
						decode = true
					case '\t', '\n', '\r':
						decode = true
					case:
						return nil, false
					}
				} else when M == .Cdata {
					switch c {
					case ']':
						if k + 2 >= live {
							return nil, false
						}
						ends = bs[k + 1] == ']' && bs[k + 2] == '>'
					case '\r':
						decode = true
					case:
						return nil, false
					}
				} else when M == .Comment {
					if c != '-' {
						return nil, false
					}
					if k + 2 >= live {
						return nil, false
					}
					if bs[k + 1] == '-' {
						if bs[k + 2] != '>' {
							return nil, false
						}
						ends = true
					}
				} else {
					if c != '?' || k + 1 >= live {
						return nil, false
					}
					ends = bs[k + 1] == '>'
				}
				if ends {
					// The run ends in this block, so `utf8_stop` judges its bytes up to its end and none past it.
					if !kernel.utf8_stop(T, b, ascii, &u, high, k) {
						return nil, false
					}
					return bs[k:], decode
				}
				k += n
				if k >= 64 {
					skip = k - 64
					break
				}
				stop &= max(u64) << k
			}
			kernel.utf8_next(T, b, ascii, &u, &high)
			bs = bs[64:]
		}
	}
}

// Reads the run of `mode` that starts at `p` one byte at a time. Returns where it ends, or the fault at the first
// byte that breaks it. A reference to an entity is judged by `dtd`, and one whose replacement holds markup ends a
// text run with the entity to descend into.
@(private, cold)
exact :: #force_no_inline proc "contextless" (p, end: [^]u8, $M: Mode, $quote: u8, dtd: ^Dtd, unread: bool, tolerated: ^bool, xml_11 := false) -> Run #no_bounds_check {
	r := exact_run(p, end, M, quote, dtd, unread, tolerated, xml_11)
	r.dtd = r.dtd && (r.kind == .None || r.entity != 0)
	return r
}

// Validates one non-ASCII UTF-8 character at `q`, rejecting XML noncharacters U+FFFE/U+FFFF and, under XML 1.1,
// literal `RestrictedChar` code points U+0080..=U+0084 and U+0086..=U+009F.
@(private)
xml_utf8_step :: #force_inline proc "contextless" (q, end: [^]u8, xml_11 := false) -> (next: [^]u8, kind: tape.Fault_Kind, detail: Detail) #no_bounds_check {
	r, step := kernel.utf8_step(q, end)
	if step == .Truncated {
		return end, .Truncated, .None
	}
	if step != .Ok {
		return q, .Bad_Char, .Invalid_Utf8
	}
	if q[0] == 0xef && non_char(q, end) {
		return q, .Bad_Char, .Non_Char
	}
	if xml_11 && q[0] == 0xc2 && q[1] <= 0x9f && q[1] != 0x85 {
		return q, .Bad_Char, .Control_Char
	}
	return r, .None, .None
}

@(private)
exact_run :: #force_inline proc "contextless" (p, end: [^]u8, $M: Mode, $quote: u8, dtd: ^Dtd, unread: bool, tolerated: ^bool, xml_11 := false) -> Run #no_bounds_check {
	q := p
	decode, declared: bool
	for {
		if q >= end {
			return {end, decode, .Truncated, .None, declared, 0}
		}
		c := q[0]
		if c >= 0x80 {
			r, kind, detail := xml_utf8_step(q, end, xml_11)
			if kind != .None {
				return {r, decode, kind, detail, declared, 0}
			}
			q = r
			continue
		}
		when M == .Text || M == .Attr {
			if c == ('<' when M == .Text else quote) {
				return {q, decode, .None, .None, declared, 0}
			}
			if c == '&' {
				n, kind, detail := reference(q, end, xml_11)
				if kind == .Bad_Char && detail == .Undeclared_Entity {
					if dtd != nil {
						entity: u32
						n, kind, detail, entity = entity_reference(dtd, q, end, M == .Attr)
						when M == .Text {
							if entity != 0 {
								return {q = q, decode = decode, kind = .Bad_Char, dtd = declared, entity = entity}
							}
						}
						declared = true
					} else if unread {
						kind, detail = .None, .None
						if tolerated != nil {
							tolerated^ = true
						}
					}
				}
				if kind != .None {
					return {q, decode, kind, detail, declared, 0}
				}
				decode = true
				q = q[n:]
				continue
			}
			when M == .Text {
				if c == ']' && intrinsics.ptr_sub(end, q) >= 3 && q[1] == ']' && q[2] == '>' {
					return {q, decode, .Bad_Char, .Cdata_End, declared, 0}
				}
				if c == '\r' {
					decode = true
				}
			} else {
				if c == '<' {
					return {q, decode, .Bad_Char, .Attribute_Lt, declared, 0}
				}
				if c == '\t' || c == '\n' || c == '\r' {
					decode = true
				}
			}
		} else when M == .Cdata {
			if c == ']' && intrinsics.ptr_sub(end, q) >= 3 && q[1] == ']' && q[2] == '>' {
				return {q, decode, .None, .None, declared, 0}
			}
			if c == '\r' {
				decode = true
			}
		} else when M == .Comment {
			if c == '-' && intrinsics.ptr_sub(end, q) >= 2 && q[1] == '-' {
				if intrinsics.ptr_sub(end, q) < 3 {
					return {end, decode, .Truncated, .None, declared, 0}
				}
				return {q, decode, .None, .None, declared, 0} if q[2] == '>' else {q, decode, .Bad_Char, .Comment_Dashes, declared, 0}
			}
		} else {
			if c == '?' && intrinsics.ptr_sub(end, q) >= 2 && q[1] == '>' {
				return {q, decode, .None, .None, declared, 0}
			}
		}
		if (c < 0x20 && c != '\t' && c != '\n' && c != '\r') || (xml_11 && c == 0x7f) {
			return {q, decode, .Bad_Char, .Control_Char, declared, 0}
		}
		q = q[1:]
	}
}
