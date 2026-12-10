package engine

import "base:intrinsics"
import "stury:lib/base/kernel"

// SIMD quote/depth/comma/comment scanning kernels and x86-64 `.V3` / base tier dispatch
// for coarse 3-wave JSON/JSONC spine parallelization.

@(private)
Spine_Quotes :: struct {
	quoted: bool,
	odd:    bool,
	depth:  [2]int,
	low:    [2]int,
}

@(private = "file")
spine_quote_run_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8) -> (res: Spine_Quotes) #no_bounds_check {
	n := len(src)
	if n == 0 {
		return
	}
	odd, parity := u64(0), u64(0)
	d0, low0, d1, low1 := 0, 0, 0, 0
	for base := 0; base < n; base += 64 {
		rem := min(64, n - base)
		valid := ~u64(0) if rem == 64 else (u64(1) << uint(rem)) - 1
		b := kernel.load_block(src, base)
		m := kernel.pack_n([4]kernel.Block{
			kernel.eq(b, '\\'),
			kernel.eq(b, '"'),
			kernel.either(kernel.eq(b, '['), kernel.eq(b, '{')),
			kernel.either(kernel.eq(b, ']'), kernel.eq(b, '}')),
		})
		esc := kernel.escaped(m[0] & valid, &odd)
		q := (m[1] & valid) &~ esc
		in0 := (kernel.prefix_xor(T, q) if q != 0 else 0) ~ parity
		opens := m[2] & valid
		closes := m[3] & valid
		braces := opens | closes
		if braces != 0 {
			for m0 := braces & (~in0 & valid); m0 != 0; m0 &= m0 - 1 {
				d0 += 1 if (opens & (m0 & (~m0 + 1))) != 0 else -1
				low0 = min(low0, d0)
			}
			for m1 := braces & (in0 & valid); m1 != 0; m1 &= m1 - 1 {
				d1 += 1 if (opens & (m1 & (~m1 + 1))) != 0 else -1
				low1 = min(low1, d1)
			}
		}
		parity = ~u64(0) if ((in0 >> uint(rem - 1)) & 1) != 0 else 0
	}
	bs := 0
	for k := n - 1; k >= 0 && src[k] == '\\'; k -= 1 {
		bs += 1
	}
	return {quoted = parity != 0, odd = (bs & 1) != 0, depth = {d0, d1}, low = {low0, low1}}
}

@(private = "file")
spine_scan_commas_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, entry_quoted: bool, entry_depth: int) -> (first_comma: int, trailing_commas: u64) #no_bounds_check {
	first_comma = -1
	n := len(src)
	if n == 0 || entry_depth < 0 {
		return
	}
	odd := u64(0)
	parity := ~u64(0) if entry_quoted else u64(0)
	depth := entry_depth
	for base := 0; base < n; base += 64 {
		rem := min(64, n - base)
		valid := ~u64(0) if rem == 64 else (u64(1) << uint(rem)) - 1
		b := kernel.load_block(src, base)
		m := kernel.pack_n([4]kernel.Block{
			kernel.eq(b, '\\'),
			kernel.eq(b, '"'),
			kernel.either(kernel.eq(b, '['), kernel.eq(b, '{')),
			kernel.either(kernel.eq(b, ']'), kernel.eq(b, '}')),
		})
		esc := kernel.escaped(m[0] & valid, &odd)
		q := (m[1] & valid) &~ esc
		in_q := (kernel.prefix_xor(T, q) if q != 0 else 0) ~ parity
		opens := m[2] & valid
		closes := m[3] & valid
		commas := kernel.pack(kernel.eq(b, ',')) & valid
		for ev := (opens | closes | commas) & (~in_q & valid); ev != 0; ev &= ev - 1 {
			idx := int(intrinsics.count_trailing_zeros(ev))
			bit := u64(1) << uint(idx)
			if (opens & bit) != 0 {
				depth += 1
			} else if (closes & bit) != 0 {
				depth -= 1
				if depth < 0 {
					return
				}
			} else if depth == 0 {
				if first_comma < 0 {
					first_comma = base + idx
				} else {
					trailing_commas += 1
				}
			}
		}
		parity = ~u64(0) if ((in_q >> uint(rem - 1)) & 1) != 0 else 0
	}
	return
}

@(private)
Spine_Lex_State :: enum u8 {
	Out,
	Quoted,
	Single_Quoted,
	Line,
	Block,
}

@(private)
Spine_Jsonc_Summary :: struct {
	end_state: Spine_Lex_State,
	depth:     int,
	low:       int,
}

@(private = "file")
skip_line_comment_end :: #force_inline proc "contextless" (src: []u8, from: int, $JSON5: bool) -> (next: int, ended: bool) #no_bounds_check {
	n := len(src)
	for p := from; p < n; {
		rem := min(64, n - p)
		valid := ~u64(0) if rem == 64 else (u64(1) << uint(rem)) - 1
		b := kernel.load_block(src, p)
		nl := kernel.pack(kernel.either(kernel.eq(b, '\n'), kernel.eq(b, '\r'))) & valid
		when JSON5 {
			ls := kernel.pack(kernel.eq(b, 0xe2)) & valid
			m := nl | ls
			if m != 0 {
				idx := int(intrinsics.count_trailing_zeros(m))
				at := p + idx
				if (nl & (u64(1) << uint(idx))) != 0 {
					return at + 1, true
				}
				if at + 2 < n && src[at + 1] == 0x80 && (src[at + 2] | 1) == 0xa9 {
					return at + 3, true
				}
				p = at + 1
				continue
			}
		} else {
			if nl != 0 {
				return p + int(intrinsics.count_trailing_zeros(nl)) + 1, true
			}
		}
		p += rem
	}
	return n, false
}

@(private = "file")
skip_block_comment_end :: #force_inline proc "contextless" (src: []u8, from: int) -> (next: int, ended: bool) #no_bounds_check {
	n := len(src)
	for p := from; p < n; {
		rel := kernel.index_byte(src[p:], '*')
		if rel < 0 {
			return n, false
		}
		at := p + rel
		if at + 1 < n && src[at + 1] == '/' {
			return at + 2, true
		}
		p = at + 1
	}
	return n, false
}

@(private = "file")
spine_jsonc_walk_impl :: #force_inline proc "contextless" (
	$T: kernel.Tier,
	$FIND_COMMAS: bool,
	$JSON5: bool,
	src: []u8,
	entry: Spine_Lex_State,
	entry_depth: int,
) -> (
	summary: Spine_Jsonc_Summary,
	first_comma: int,
	trailing_commas: u64,
) #no_bounds_check {
	first_comma = -1
	n := len(src)
	when FIND_COMMAS {
		if n == 0 || entry_depth < 0 {
			return
		}
	}
	state := entry
	depth := entry_depth
	low := 0
	pos := 0
	for pos < n {
		switch state {
		case .Line:
			ended: bool
			pos, ended = skip_line_comment_end(src, pos, JSON5)
			if ended {
				state = .Out
			}
		case .Block:
			ended: bool
			pos, ended = skip_block_comment_end(src, pos)
			if ended {
				state = .Out
			}
		case .Out, .Quoted, .Single_Quoted:
			odd := u64(0)
			when !JSON5 {
				parity := ~u64(0) if state == .Quoted else u64(0)
			}
			for pos < n {
				rem := min(64, n - pos)
				valid := ~u64(0) if rem == 64 else (u64(1) << uint(rem)) - 1
				b := kernel.load_block(src, pos)
				m := kernel.pack_n([4]kernel.Block{
					kernel.eq(b, '\\'),
					kernel.eq(b, '"'),
					kernel.either(kernel.eq(b, '['), kernel.eq(b, '{')),
					kernel.either(kernel.eq(b, ']'), kernel.eq(b, '}')),
				})
				slashes := kernel.pack(kernel.eq(b, '/')) & valid
				when FIND_COMMAS {
					commas := kernel.pack(kernel.eq(b, ',')) & valid
				}
				esc := kernel.escaped(m[0] & valid, &odd)
				dq := (m[1] & valid) &~ esc
				unquoted: u64
				has_sl: bool
				first_sl := 0
				mask := valid
				when JSON5 {
					sq := (kernel.pack(kernel.eq(b, '\'')) & valid) &~ esc
					next_state := state
					if (state == .Quoted && dq == 0) || (state == .Single_Quoted && sq == 0) {
						pos += rem
						continue
					}
					if (state == .Out || state == .Quoted) && sq == 0 {
						p0 := ~u64(0) if state == .Quoted else u64(0)
						in_q := (kernel.prefix_xor(T, dq) if dq != 0 else 0) ~ p0
						unquoted = ~in_q & valid
						us := slashes & unquoted
						if intrinsics.expect(us != 0, false) {
							first_sl = int(intrinsics.count_trailing_zeros(us))
							mask = (u64(1) << uint(first_sl)) - 1
							has_sl = true
						} else {
							next_state = .Quoted if ((in_q >> uint(rem - 1)) & 1) != 0 else .Out
						}
					} else if (state == .Out || state == .Single_Quoted) && dq == 0 {
						p0 := ~u64(0) if state == .Single_Quoted else u64(0)
						in_q := (kernel.prefix_xor(T, sq) if sq != 0 else 0) ~ p0
						unquoted = ~in_q & valid
						us := slashes & unquoted
						if intrinsics.expect(us != 0, false) {
							first_sl = int(intrinsics.count_trailing_zeros(us))
							mask = (u64(1) << uint(first_sl)) - 1
							has_sl = true
						} else {
							next_state = .Single_Quoted if ((in_q >> uint(rem - 1)) & 1) != 0 else .Out
						}
					} else {
						out_mask := u64(0)
						cur := u32(0)
						st := state
						for ev_q := dq | sq | slashes; ev_q != 0; {
							idx := u32(intrinsics.count_trailing_zeros(ev_q))
							bit := u64(1) << idx
							ev_q &= ev_q - 1
							switch st {
							case .Out:
								if idx > cur {
									out_mask |= ((u64(1) << idx) - 1) &~ ((u64(1) << cur) - 1)
								}
								if (dq & bit) != 0 {
									st = .Quoted
								} else if (sq & bit) != 0 {
									st = .Single_Quoted
								} else {
									first_sl = int(idx)
									mask = (u64(1) << idx) - 1
									has_sl = true
									ev_q = 0
								}
							case .Quoted:
								if (dq & bit) != 0 {
									st = .Out
									cur = idx + 1
								}
							case .Single_Quoted:
								if (sq & bit) != 0 {
									st = .Out
									cur = idx + 1
								}
							case .Line, .Block:
							}
						}
						if !has_sl && st == .Out && cur < u32(rem) {
							out_mask |= valid &~ ((u64(1) << cur) - 1)
						}
						unquoted = out_mask
						next_state = st
					}
				} else {
					in_q := (kernel.prefix_xor(T, dq) if dq != 0 else 0) ~ parity
					unquoted = ~in_q & valid
					us := slashes & unquoted
					if intrinsics.expect(us != 0, false) {
						first_sl = int(intrinsics.count_trailing_zeros(us))
						mask = (u64(1) << uint(first_sl)) - 1
						has_sl = true
					}
				}
				opens := m[2] & mask
				closes := m[3] & mask
				when FIND_COMMAS {
					for ev := (opens | closes | (commas & mask)) & (unquoted & mask); ev != 0; ev &= ev - 1 {
						idx := int(intrinsics.count_trailing_zeros(ev))
						bit := u64(1) << uint(idx)
						if (opens & bit) != 0 {
							depth += 1
						} else if (closes & bit) != 0 {
							depth -= 1
							if depth < 0 {
								return
							}
						} else if depth == 0 {
							if first_comma < 0 {
								first_comma = pos + idx
							} else {
								trailing_commas += 1
							}
						}
					}
				} else {
					for ev := (opens | closes) & (unquoted & mask); ev != 0; ev &= ev - 1 {
						bit := ev & (~ev + 1)
						depth += 1 if (opens & bit) != 0 else -1
						low = min(low, depth)
					}
				}
				if intrinsics.expect(!has_sl, true) {
					when JSON5 {
						state = next_state
					} else {
						parity = ~u64(0) if ((unquoted >> uint(rem - 1)) & 1) == 0 else 0
					}
					pos += rem
					continue
				}
				sl_pos := pos + first_sl
				if sl_pos + 1 < n {
					if src[sl_pos + 1] == '/' {
						pos = sl_pos + 2
						state = .Line
						when !JSON5 {
							parity = 0
						}
						break
					} else if src[sl_pos + 1] == '*' {
						pos = sl_pos + 2
						state = .Block
						when !JSON5 {
							parity = 0
						}
						break
					}
				}
				pos = sl_pos + 1
				odd = 0
				when JSON5 {
					state = .Out
				} else {
					parity = 0
				}
			}
			when !JSON5 {
				if state == .Out || state == .Quoted {
					state = .Quoted if parity != 0 else .Out
				}
			}
		}
	}
	summary = {end_state = state, depth = depth, low = low}
	return
}

@(private = "file")
spine_jsonc_scan_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
	summary, _, _ := spine_jsonc_walk_impl(T, false, false, src, entry, 0)
	return summary
}

@(private = "file")
spine_jsonc_commas_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
	_, first_comma, trailing_commas := spine_jsonc_walk_impl(T, true, false, src, entry, entry_depth)
	return first_comma, trailing_commas
}

@(private = "file")
spine_json5_scan_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
	summary, _, _ := spine_jsonc_walk_impl(T, false, true, src, entry, 0)
	return summary
}

@(private = "file")
spine_json5_commas_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
	_, first_comma, trailing_commas := spine_jsonc_walk_impl(T, true, true, src, entry, entry_depth)
	return first_comma, trailing_commas
}

// x86-64 `.V3` (AVX2 + BMI2 + PCLMUL) kernels kept out-of-line so `.V2` stays clean of AVX instructions.
when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
	@(private = "file", enable_target_feature = kernel.FEATURES[.V3])
	spine_quote_run_v3 :: #force_no_inline proc "contextless" (src: []u8) -> Spine_Quotes {
		return spine_quote_run_impl(.V3, src)
	}

	@(private = "file", enable_target_feature = kernel.FEATURES[.V3])
	spine_scan_commas_v3 :: #force_no_inline proc "contextless" (src: []u8, entry_quoted: bool, entry_depth: int) -> (int, u64) {
		return spine_scan_commas_impl(.V3, src, entry_quoted, entry_depth)
	}

	@(private = "file", enable_target_feature = kernel.FEATURES[.V3])
	spine_jsonc_scan_v3 :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
		return spine_jsonc_scan_impl(.V3, src, entry)
	}

	@(private = "file", enable_target_feature = kernel.FEATURES[.V3])
	spine_jsonc_commas_v3 :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
		return spine_jsonc_commas_impl(.V3, src, entry, entry_depth)
	}

	@(private = "file", enable_target_feature = kernel.FEATURES[.V3])
	spine_json5_scan_v3 :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
		return spine_json5_scan_impl(.V3, src, entry)
	}

	@(private = "file", enable_target_feature = kernel.FEATURES[.V3])
	spine_json5_commas_v3 :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
		return spine_json5_commas_impl(.V3, src, entry, entry_depth)
	}
}

@(private = "file", enable_target_feature = kernel.FEATURES[kernel.Tier(0)])
spine_quote_run_base :: #force_no_inline proc "contextless" (src: []u8) -> Spine_Quotes {
	return spine_quote_run_impl(kernel.Tier(0), src)
}

@(private = "file", enable_target_feature = kernel.FEATURES[kernel.Tier(0)])
spine_scan_commas_base :: #force_no_inline proc "contextless" (src: []u8, entry_quoted: bool, entry_depth: int) -> (int, u64) {
	return spine_scan_commas_impl(kernel.Tier(0), src, entry_quoted, entry_depth)
}

@(private = "file", enable_target_feature = kernel.FEATURES[kernel.Tier(0)])
spine_jsonc_scan_base :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
	return spine_jsonc_scan_impl(kernel.Tier(0), src, entry)
}

@(private = "file", enable_target_feature = kernel.FEATURES[kernel.Tier(0)])
spine_jsonc_commas_base :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
	return spine_jsonc_commas_impl(kernel.Tier(0), src, entry, entry_depth)
}

@(private = "file", enable_target_feature = kernel.FEATURES[kernel.Tier(0)])
spine_json5_scan_base :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
	return spine_json5_scan_impl(kernel.Tier(0), src, entry)
}

@(private = "file", enable_target_feature = kernel.FEATURES[kernel.Tier(0)])
spine_json5_commas_base :: #force_no_inline proc "contextless" (src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
	return spine_json5_commas_impl(kernel.Tier(0), src, entry, entry_depth)
}

@(private)
spine_quote_run :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8) -> Spine_Quotes {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_quote_run_v3(src)
		}
	}
	return spine_quote_run_base(src)
}

@(private)
spine_scan_commas :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8, entry_quoted: bool, entry_depth: int) -> (int, u64) {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_scan_commas_v3(src, entry_quoted, entry_depth)
		}
	}
	return spine_scan_commas_base(src, entry_quoted, entry_depth)
}

@(private)
spine_jsonc_scan :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_jsonc_scan_v3(src, entry)
		}
	}
	return spine_jsonc_scan_base(src, entry)
}

@(private)
spine_jsonc_commas :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_jsonc_commas_v3(src, entry, entry_depth)
		}
	}
	return spine_jsonc_commas_base(src, entry, entry_depth)
}

@(private)
spine_json5_scan :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_json5_scan_v3(src, entry)
		}
	}
	return spine_json5_scan_base(src, entry)
}

@(private)
spine_json5_commas :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_json5_commas_v3(src, entry, entry_depth)
		}
	}
	return spine_json5_commas_base(src, entry, entry_depth)
}

@(private)
find_spine_close :: proc "contextless" (sub: []u8, start_depth: int, start_quoted: bool) -> (rel: int, is_arr_close: bool) #no_bounds_check {
	depth, quoted, esc := start_depth, start_quoted, false
	for b, i in sub {
		if esc {
			esc = false
			continue
		}
		if quoted {
			if b == '\\' {
				esc = true
			} else if b == '"' {
				quoted = false
			}
			continue
		}
		switch b {
		case '"':      quoted = true
		case '[', '{': depth += 1
		case ']', '}':
			depth -= 1
			if depth < 0 {
				return i, b == ']'
			}
		}
	}
	return -1, false
}

@(private)
find_spine_close_jsonc :: proc "contextless" (sub: []u8, start_depth: int, start_state: Spine_Lex_State, json5 := false) -> (rel: int, is_arr_close: bool) #no_bounds_check {
	depth := start_depth
	state := start_state
	esc := false
	n := len(sub)
	for i := 0; i < n; {
		switch state {
		case .Line:
			if sub[i] == '\n' || sub[i] == '\r' {
				state = .Out
				i += 1
			} else if json5 && sub[i] == 0xe2 && i + 2 < n && sub[i + 1] == 0x80 && (sub[i + 2] | 1) == 0xa9 {
				state = .Out
				i += 3
			} else {
				i += 1
			}
		case .Block:
			if sub[i] == '*' && i + 1 < n && sub[i + 1] == '/' {
				state = .Out
				i += 2
			} else {
				i += 1
			}
		case .Quoted:
			b := sub[i]
			if esc {
				esc = false
			} else if b == '\\' {
				esc = true
			} else if b == '"' {
				state = .Out
			}
			i += 1
		case .Single_Quoted:
			b := sub[i]
			if esc {
				esc = false
			} else if b == '\\' {
				esc = true
			} else if b == '\'' {
				state = .Out
			}
			i += 1
		case .Out:
			switch sub[i] {
			case '"':
				state = .Quoted
				i += 1
			case '\'':
				if json5 {
					state = .Single_Quoted
				}
				i += 1
			case '/':
				if i + 1 < n && sub[i + 1] == '/' {
					state = .Line
					i += 2
				} else if i + 1 < n && sub[i + 1] == '*' {
					state = .Block
					i += 2
				} else {
					i += 1
				}
			case '[', '{':
				depth += 1
				i += 1
			case ']', '}':
				depth -= 1
				if depth < 0 {
					return i, sub[i] == ']'
				}
				i += 1
			case:
				i += 1
			}
		}
	}
	return -1, false
}
