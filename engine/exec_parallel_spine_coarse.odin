package engine

import "base:intrinsics"
import "base:runtime"
import "stury:json"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// Coarse 3-wave JSON spine parallelization: parallel quote/depth scan, parallel top-level comma
// partitioning, and wave-bounded zero-copy chunk evaluation with deterministic ordered output.

@(private)
Spine_Quotes :: struct {
	quoted: bool,
	odd:    bool,
	depth:  [2]int,
	low:    [2]int,
}

@(private)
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

@(private)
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
skip_line_comment_end :: #force_inline proc "contextless" (src: []u8, from: int) -> (next: int, ended: bool) #no_bounds_check {
	n := len(src)
	for p := from; p < n; p += 64 {
		rem := min(64, n - p)
		valid := ~u64(0) if rem == 64 else (u64(1) << uint(rem)) - 1
		b := kernel.load_block(src, p)
		m := kernel.pack(kernel.either(kernel.eq(b, '\n'), kernel.eq(b, '\r'))) & valid
		if m != 0 {
			return p + int(intrinsics.count_trailing_zeros(m)) + 1, true
		}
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

@(private)
spine_jsonc_scan_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary #no_bounds_check {
	n := len(src)
	state := entry
	depth, low := 0, 0
	pos := 0
	for pos < n {
		switch state {
		case .Line:
			ended: bool
			pos, ended = skip_line_comment_end(src, pos)
			if ended {
				state = .Out
			}
		case .Block:
			ended: bool
			pos, ended = skip_block_comment_end(src, pos)
			if ended {
				state = .Out
			}
		case .Out, .Quoted:
			odd := u64(0)
			parity := ~u64(0) if state == .Quoted else u64(0)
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
				esc := kernel.escaped(m[0] & valid, &odd)
				q := (m[1] & valid) &~ esc
				in_q := (kernel.prefix_xor(T, q) if q != 0 else 0) ~ parity
				unquoted_slash := slashes & (~in_q & valid)
				if unquoted_slash == 0 {
					opens := m[2] & valid
					closes := m[3] & valid
					for ev := (opens | closes) & (~in_q & valid); ev != 0; ev &= ev - 1 {
						bit := ev & (~ev + 1)
						depth += 1 if (opens & bit) != 0 else -1
						low = min(low, depth)
					}
					parity = ~u64(0) if ((in_q >> uint(rem - 1)) & 1) != 0 else 0
					pos += rem
					continue
				}
				first_sl := int(intrinsics.count_trailing_zeros(unquoted_slash))
				before_mask := (u64(1) << uint(first_sl)) - 1
				opens := m[2] & before_mask
				closes := m[3] & before_mask
				for ev := (opens | closes) & (~in_q & before_mask); ev != 0; ev &= ev - 1 {
					bit := ev & (~ev + 1)
					depth += 1 if (opens & bit) != 0 else -1
					low = min(low, depth)
				}
				sl_pos := pos + first_sl
				if sl_pos + 1 < n {
					if src[sl_pos + 1] == '/' {
						pos = sl_pos + 2
						state = .Line
						parity = 0
						break
					} else if src[sl_pos + 1] == '*' {
						pos = sl_pos + 2
						state = .Block
						parity = 0
						break
					}
				}
				pos = sl_pos + 1
				parity, odd = 0, 0
			}
			if state == .Out || state == .Quoted {
				state = .Quoted if parity != 0 else .Out
			}
		}
	}
	return {end_state = state, depth = depth, low = low}
}

@(private)
spine_jsonc_commas_impl :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (first_comma: int, trailing_commas: u64) #no_bounds_check {
	first_comma = -1
	n := len(src)
	if n == 0 || entry_depth < 0 {
		return
	}
	state := entry
	depth := entry_depth
	pos := 0
	for pos < n {
		switch state {
		case .Line:
			ended: bool
			pos, ended = skip_line_comment_end(src, pos)
			if ended {
				state = .Out
			}
		case .Block:
			ended: bool
			pos, ended = skip_block_comment_end(src, pos)
			if ended {
				state = .Out
			}
		case .Out, .Quoted:
			odd := u64(0)
			parity := ~u64(0) if state == .Quoted else u64(0)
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
				commas := kernel.pack(kernel.eq(b, ',')) & valid
				esc := kernel.escaped(m[0] & valid, &odd)
				q := (m[1] & valid) &~ esc
				in_q := (kernel.prefix_xor(T, q) if q != 0 else 0) ~ parity
				unquoted_slash := slashes & (~in_q & valid)
				if unquoted_slash == 0 {
					opens := m[2] & valid
					closes := m[3] & valid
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
								first_comma = pos + idx
							} else {
								trailing_commas += 1
							}
						}
					}
					parity = ~u64(0) if ((in_q >> uint(rem - 1)) & 1) != 0 else 0
					pos += rem
					continue
				}
				first_sl := int(intrinsics.count_trailing_zeros(unquoted_slash))
				before_mask := (u64(1) << uint(first_sl)) - 1
				opens := m[2] & before_mask
				closes := m[3] & before_mask
				c_before := commas & before_mask
				for ev := (opens | closes | c_before) & (~in_q & before_mask); ev != 0; ev &= ev - 1 {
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
				sl_pos := pos + first_sl
				if sl_pos + 1 < n {
					if src[sl_pos + 1] == '/' {
						pos = sl_pos + 2
						state = .Line
						parity = 0
						break
					} else if src[sl_pos + 1] == '*' {
						pos = sl_pos + 2
						state = .Block
						parity = 0
						break
					}
				}
				pos = sl_pos + 1
				parity, odd = 0, 0
			}
			if state == .Out || state == .Quoted {
				state = .Quoted if parity != 0 else .Out
			}
		}
	}
	return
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

@(private = "file")
spine_quote_run :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8) -> Spine_Quotes {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_quote_run_v3(src)
		}
	}
	return spine_quote_run_base(src)
}

@(private = "file")
spine_scan_commas :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8, entry_quoted: bool, entry_depth: int) -> (int, u64) {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_scan_commas_v3(src, entry_quoted, entry_depth)
		}
	}
	return spine_scan_commas_base(src, entry_quoted, entry_depth)
}

@(private = "file")
spine_jsonc_scan :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8, entry: Spine_Lex_State) -> Spine_Jsonc_Summary {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_jsonc_scan_v3(src, entry)
		}
	}
	return spine_jsonc_scan_base(src, entry)
}

@(private = "file")
spine_jsonc_commas :: #force_inline proc "contextless" (tier: kernel.Tier, src: []u8, entry: Spine_Lex_State, entry_depth: int) -> (int, u64) {
	when !kernel.NO_SIMD && ODIN_ARCH == .amd64 {
		if tier == .V3 {
			return spine_jsonc_commas_v3(src, entry, entry_depth)
		}
	}
	return spine_jsonc_commas_base(src, entry, entry_depth)
}

@(private = "file")
Spine_Quote_Chunk :: struct {
	lo, hi:          int,
	q:               Spine_Quotes,
	js:              Spine_Jsonc_Summary,
	entry_quoted:    bool,
	entry_state:     Spine_Lex_State,
	entry_depth:     int,
	comma_rel:       int,
	trailing_commas: u64,
}

@(private = "file")
Spine_Part :: struct {
	lo, hi:   int,
	base_idx: u64,
}

@(private = "file")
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

@(private = "file")
find_spine_close_jsonc :: proc "contextless" (sub: []u8, start_depth: int, start_state: Spine_Lex_State) -> (rel: int, is_arr_close: bool) #no_bounds_check {
	depth := start_depth
	state := start_state
	esc := false
	n := len(sub)
	for i := 0; i < n; {
		switch state {
		case .Line:
			if sub[i] == '\n' || sub[i] == '\r' {
				state = .Out
			}
			i += 1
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
		case .Out:
			switch sub[i] {
			case '"':
				state = .Quoted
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

// Coarse 3-wave Hint 1 execution for strict JSON and JSONC arrays.
@(private)
exec_spine_coarse_parallel :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> (res: Exec_Result, handled: bool) {
	is_jsonc := dec.entry.id == .Jsonc
	if (dec.entry.id != .Json && !is_jsonc) || opts.read.pieces != nil || opts.read.tolerate != {} || opts.read.budget != {} || opts.max_bytes != 0 || dec.keep_origins {
		return {}, false
	}
	jspec := json.Spec.Jsonc if is_jsonc else json.Spec.Json
	sp := &plan.hints.split
	at, _, sok := json.spine(src, jspec, {dups = opts.read.dups, budget = opts.read.budget})
	if !sok || int(at) + 1 >= len(src) {
		return {}, false
	}
	inner := src[at + 1:]
	n_inner := len(inner)
	workers := opts.runner.threads + 1
	wave_parts := clamp(workers * 6, 16, tape.MAX_RECORD_CHUNKS)
	is_gather := sp.kind == .Collect || sp.kind == .Reduce
	chunk_min := max(min(SPINE_PARALLEL_FROM / 16, 16384), 2048)
	want: int
	if !is_gather && n_inner > COARSE_WAVE_BYTES + COARSE_WAVE_BYTES / 2 {
		n_waves := max(n_inner / COARSE_WAVE_BYTES, 2)
		want = min(n_waves * wave_parts, n_inner / chunk_min, 1024)
	} else {
		want = min(wave_parts, n_inner / chunk_min, tape.MAX_RECORD_CHUNKS)
	}
	if want < 2 {
		return {}, false
	}

	stack_qchunks: [tape.MAX_RECORD_CHUNKS]Spine_Quote_Chunk
	qchunks_heap: []Spine_Quote_Chunk
	qchunks := stack_qchunks[:]
	if want > len(stack_qchunks) {
		qerr: runtime.Allocator_Error
		qchunks_heap, qerr = make([]Spine_Quote_Chunk, want, opts.allocator)
		if qerr != nil {
			return {err = .No_Memory, read_err = qerr}, true
		}
		qchunks = qchunks_heap
	}
	defer if qchunks_heap != nil {
		delete(qchunks_heap, opts.allocator)
	}
	qnc, lo := 0, 0
	for k in 0 ..< want {
		hi := n_inner if k == want - 1 else max(lo, n_inner * (k + 1) / want)
		if k < want - 1 && hi < n_inner && hi > lo {
			if is_jsonc {
				if nl := kernel.index_byte(inner[hi:min(hi + 4096, n_inner)], '\n'); nl >= 0 {
					hi += nl + 1
				} else {
					for hi < n_inner && hi > lo && (inner[hi - 1] == '\\' || inner[hi - 1] == '/' || inner[hi - 1] == '*') {
						hi += 1
					}
				}
			} else {
				for hi < n_inner && hi > lo && inner[hi - 1] == '\\' {
					hi += 1
				}
			}
		}
		if hi > lo {
			qchunks[qnc] = {lo = lo, hi = hi}
			qnc += 1
			lo = hi
		}
		if lo >= n_inner {
			break
		}
	}
	if qnc < 2 {
		return {}, false
	}

	tier := kernel.tier()

	Quote_Job :: struct {
		inner:    []u8,
		chunks:   []Spine_Quote_Chunk,
		tier:     kernel.Tier,
		is_jsonc: bool,
	}
	qjob := Quote_Job{inner = inner, chunks = qchunks[:qnc], tier = tier, is_jsonc = is_jsonc}
	tape.fan_each(opts.runner, qnc, proc(arg: rawptr, k: int) {
		j := (^Quote_Job)(arg)
		c := &j.chunks[k]
		if j.is_jsonc {
			c.js = spine_jsonc_scan(j.tier, j.inner[c.lo:c.hi], .Out)
		} else {
			c.q = spine_quote_run(j.tier, j.inner[c.lo:c.hi])
		}
	}, &qjob)

	close_chunk := -1
	if is_jsonc {
		state := Spine_Lex_State.Out
		depth := 0
		for k in 0 ..< qnc {
			c := &qchunks[k]
			c.entry_state, c.entry_depth = state, depth
			if state != .Out {
				c.js = spine_jsonc_scan(tier, inner[c.lo:c.hi], state)
			}
			if depth + c.js.low < 0 {
				close_chunk = k
				break
			}
			depth += c.js.depth
			state = c.js.end_state
		}
	} else {
		quoted, depth := false, 0
		for k in 0 ..< qnc {
			c := &qchunks[k]
			c.entry_quoted, c.entry_depth = quoted, depth
			g := 1 if quoted else 0
			if depth + c.q.low[g] < 0 {
				close_chunk = k
				break
			}
			depth += c.q.depth[g]
			quoted = quoted != c.q.quoted
			if k < qnc - 1 && c.q.odd {
				return {}, false
			}
		}
	}
	if close_chunk < 0 {
		return {}, false
	}
	cc := qchunks[close_chunk]
	close_rel: int
	is_arr_close: bool
	if is_jsonc {
		close_rel, is_arr_close = find_spine_close_jsonc(inner[cc.lo:cc.hi], cc.entry_depth, cc.entry_state)
	} else {
		close_rel, is_arr_close = find_spine_close(inner[cc.lo:cc.hi], cc.entry_depth, cc.entry_quoted)
	}
	if close_rel < 0 || !is_arr_close {
		return {}, false
	}
	close_inner_off := cc.lo + close_rel
	abs_close := int(at + 1) + close_inner_off

	shell_len := int(at) + 2 + len(src) - (abs_close + 1)
	if shell_len > max(len(src) / 2, 1 << 20) {
		return {}, false
	}
	shell, sh_err := make([]u8, shell_len, opts.allocator)
	if sh_err != nil {
		return {err = .No_Memory, read_err = sh_err}, true
	}
	defer delete(shell, opts.allocator)
	copy(shell, src[:at])
	shell[at], shell[at + 1] = '[', ']'
	copy(shell[at + 2:], src[abs_close + 1:])

	v_opts := json.Options{dups = opts.read.dups, runner = opts.runner}
	if json.validate(shell, jspec, v_opts) != nil {
		return {}, false
	}
	if ans, ferr := json.find(shell, sp.prefix, jspec, {stop_early = true}, v_opts, opts.allocator); ferr != nil || ans.outcome != .Found || ans.kind != .Array || ans.lo != at {
		return {}, false
	}

	Comma_Job :: struct {
		inner:           []u8,
		chunks:          []Spine_Quote_Chunk,
		close_chunk:     int,
		close_inner_off: int,
		tier:            kernel.Tier,
		is_jsonc:        bool,
	}
	cjob := Comma_Job{inner = inner, chunks = qchunks[:close_chunk + 1], close_chunk = close_chunk, close_inner_off = close_inner_off, tier = tier, is_jsonc = is_jsonc}
	tape.fan_each(opts.runner, close_chunk + 1, proc(arg: rawptr, k: int) {
		j := (^Comma_Job)(arg)
		c := &j.chunks[k]
		hi := j.close_inner_off if k == j.close_chunk else c.hi
		if hi <= c.lo {
			c.comma_rel, c.trailing_commas = -1, 0
			return
		}
		if j.is_jsonc {
			c.comma_rel, c.trailing_commas = spine_jsonc_commas(j.tier, j.inner[c.lo:hi], c.entry_state, c.entry_depth)
		} else {
			c.comma_rel, c.trailing_commas = spine_scan_commas(j.tier, j.inner[c.lo:hi], c.entry_quoted, c.entry_depth)
		}
	}, &cjob)

	stack_parts: [tape.MAX_RECORD_CHUNKS + 1]Spine_Part
	parts_heap: []Spine_Part
	parts := stack_parts[:]
	if close_chunk + 2 > len(stack_parts) {
		perr: runtime.Allocator_Error
		parts_heap, perr = make([]Spine_Part, close_chunk + 2, opts.allocator)
		if perr != nil {
			return {err = .No_Memory, read_err = perr}, true
		}
		parts = parts_heap
	}
	defer if parts_heap != nil {
		delete(parts_heap, opts.allocator)
	}
	np, prev := 0, int(at) + 1
	acc, pending_elem := u64(0), u64(0)
	for k in 0 ..= close_chunk {
		if crel := qchunks[k].comma_rel; crel >= 0 {
			cabs := int(at + 1) + qchunks[k].lo + crel
			parts[np] = {lo = prev, hi = cabs, base_idx = acc}
			acc += pending_elem + 1
			np += 1
			prev = cabs + 1
			pending_elem = qchunks[k].trailing_commas
		}
	}
	parts[np] = {lo = prev, hi = abs_close, base_idx = acc}
	np += 1
	if np < 2 {
		return {}, false
	}

	use_partial := dec.entry.supports_scan && sp.each_demand.mode == .Partial
	dem, dem_owned, derr := prepare_demand(&sp.each_demand if use_partial else nil, dec.keep_facts || !use_partial, opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}, true
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}

	is_length := sp.kind == .Length && sp.has_each
	gather_cb := spine_gather_cb(sp.kind, opts)
	collect_compact := sp.kind == .Collect && opts.spine_collect_compact && !sp.has_tail
	// Stream balanced waves incrementally for `.Stream` and `.Length` to bound peak RSS while keeping full per-wave parallelism.
	use_waves := !is_gather
	max_wave_parts := wave_parts + wave_parts / 2
	slot_count := min(np, max_wave_parts) if use_waves else np

	slots, serr := make([]Coarse_Chunk_Slot, slot_count, opts.allocator)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}, true
	}
	defer {
		for &s in slots {
			coarse_chunk_slot_destroy(&s)
		}
		delete(slots, opts.allocator)
	}

	Spine_Eval_Job :: struct {
		dec:             ^Decision,
		sp:              ^query.Per_Element_Split,
		src:             []u8,
		jspec:           json.Spec,
		dem:             ^tape.Demand,
		clear_partial:   bool,
		opts:            ^Exec_Options,
		parts:           []Spine_Part,
		slots:           []Coarse_Chunk_Slot,
		wave_base:       int,
		total_parts:     int,
		is_length:       bool,
		is_gather:       bool,
		collect_compact: bool,
		alloc_wrap:      hook.Locked_Allocator,
	}

	job := Spine_Eval_Job{
		dec             = dec,
		sp              = sp,
		src             = src,
		jspec           = jspec,
		dem             = &dem,
		clear_partial   = !use_partial,
		opts            = opts,
		parts           = parts[:np],
		slots           = slots,
		total_parts     = np,
		is_length       = is_length,
		is_gather       = is_gather,
		collect_compact = collect_compact,
	}
	hook.locked_allocator_init(&job.alloc_wrap, opts.allocator)

	Spine_Emit_Ctx :: struct {
		slot:            ^Coarse_Chunk_Slot,
		collect_compact: bool,
		store_slices:    bool,
	}

	spine_chunk_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
		sc := (^Spine_Emit_Ctx)(data)
		slot := sc.slot
		if sc.collect_compact {
			trimmed := bytes[:len(bytes) - 1] if (len(bytes) > 0 && bytes[len(bytes) - 1] == '\n') else bytes
			if slot.item_count > 0 {
				if _, aerr := append(&slot.out_buf, ','); aerr != nil {
					slot.err, slot.read_err = .No_Memory, aerr
					return false
				}
			}
			if _, aerr := append(&slot.out_buf, ..trimmed); aerr != nil {
				slot.err, slot.read_err = .No_Memory, aerr
				return false
			}
			slot.item_count += 1
			slot.emitted_items += 1
			return true
		}
		off := len(slot.out_buf)
		if _, aerr := append(&slot.out_buf, ..bytes); aerr != nil {
			slot.err, slot.read_err = .No_Memory, aerr
			return false
		}
		if sc.store_slices && !slot_push_slice(slot, off, len(bytes)) {
			return false
		}
		slot.emitted_items += 1
		return true
	}

	run_part :: proc(arg: rawptr, k: int) {
		j := (^Spine_Eval_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		part_idx := j.wave_base + k
		slot := &j.slots[k]
		p := j.parts[part_idx]
		plen := p.hi - p.lo
		is_last := part_idx == j.total_parts - 1
		store_slices := (j.is_gather && !j.collect_compact) || (!j.is_length && !j.is_gather && !j.opts.coalesce_emit)
		if !j.is_length {
			if slot.out_buf.allocator.procedure == nil {
				slot.out_buf.allocator = lalloc
			}
			want_cap := max(plen * (2 if j.opts.fast_json_each == .Pretty2 else 1), 256)
			if cap(slot.out_buf) < want_cap {
				if rerr := reserve(&slot.out_buf, want_cap); rerr != nil {
					slot.err, slot.read_err = .No_Memory, rerr
					return
				}
			}
		}
		if store_slices {
			if slot.offs.allocator.procedure == nil {
				slot.offs.allocator = lalloc
			}
			if slot.lens.allocator.procedure == nil {
				slot.lens.allocator = lalloc
			}
		}

		lr, open_ok := open_spine_part_records(j.src, p.lo, p.hi, is_last, j.jspec, j.opts.read.dups, lalloc)
		if !open_ok {
			slot.read_err_fallback = true
			return
		}
		defer tape.destroy_records(&lr)

		wctx := j.opts.eval_each_ctx
		has_wctx := false
		defer if has_wctx && j.opts.workers.fini != nil {
			j.opts.workers.fini(j.opts.eval_each_ctx, part_idx, wctx)
		}

		sc := Spine_Emit_Ctx{slot = slot, collect_compact = j.collect_compact, store_slices = store_slices}
		local_idx := u64(0)
		out_recs: [RECORD_BATCH_SIZE]tape.Record = ---
		docs: [RECORD_BATCH_SIZE]tape.Document = ---
		for {
			n := json.records_scan(&lr, j.dem, out_recs[:], docs[:], {}, lalloc)
			if n == 0 {
				break
			}
			for i in 0 ..< n {
				r_info := out_recs[i]
				if r_info.err != nil {
					slot.read_err_fallback = true
					slot.read_err = r_info.err
					return
				}
				slot.records += 1
				raw := record_slice(j.src, r_info)
				rec_idx := p.base_idx + local_idx
				local_idx += 1

				if !j.is_length && !j.sp.has_each && can_fast_json_doc(j.dec, &docs[i], j.opts.fast_json_each, j.opts) {
					off := len(slot.out_buf)
					if j.collect_compact && slot.item_count > 0 {
						if _, aerr := append(&slot.out_buf, ','); aerr != nil {
							slot.err, slot.read_err = .No_Memory, aerr
							return
						}
					}
					if append_fast_json_doc(&slot.out_buf, &docs[i], .Compact if j.is_gather else j.opts.fast_json_each, !j.is_gather) {
						if j.collect_compact {
							slot.item_count += 1
						} else if store_slices && !slot_push_slice(slot, off, len(slot.out_buf) - off) {
							return
						}
						slot.emitted_items += 1
						continue
					}
					resize(&slot.out_buf, off)
				}

				if !has_wctx {
					if j.opts.workers.init != nil {
						wctx = j.opts.workers.init(j.opts.eval_each_ctx, part_idx, lalloc)
					}
					has_wctx = true
				}
				doc_val := docs[i]
				if j.clear_partial && doc_val.partial != nil {
					doc_val.partial = nil
				}
				meta := Record_Meta{
					file_index   = j.opts.file_index,
					file_path    = j.opts.file_path,
					record_index = rec_idx,
					lo           = r_info.lo,
					hi           = r_info.hi,
					raw_bytes    = raw,
				}
				if j.is_length {
					cnt, cerr := j.opts.eval_each_count(wctx, &doc_val, meta)
					if cerr != .None {
						slot.err, slot.tainted = cerr, cerr == .Tainted
						return
					}
					slot.item_count += cnt
					continue
				}
				eval_err := j.opts.eval_each(wctx, &doc_val, meta, Emitter{fn = spine_chunk_emit_fn, data = &sc})
				if slot.err == .No_Memory {
					return
				}
				if eval_err != .None {
					slot.err, slot.tainted = eval_err, eval_err == .Tainted
					return
				}
			}
		}
		if !spine_part_ended_cleanly(j.src, &lr, p.hi, is_last, slot.records, j.jspec) {
			slot.read_err_fallback = true
			if slot.read_err == nil {
				slot.read_err = lr.err
			}
		}
	}

	if use_waves {
		total_count := u64(0)
		for wave_base := 0; wave_base < np; {
			rem := np - wave_base
			wave_n := rem if rem <= max_wave_parts else wave_parts
			if wave_base > 0 {
				for k in 0 ..< wave_n {
					reset_spine_slot(&slots[k])
				}
			}
			job.wave_base = wave_base
			tape.fan_each(opts.runner, wave_n, run_part, &job)
			wave_base += wave_n

			for k in 0 ..< wave_n {
				slot := &slots[k]
				if slot.err == .No_Memory {
					return {err = .No_Memory, read_err = slot.read_err}, true
				}
				if slot.read_err_fallback && res.emitted == 0 && !is_length {
					return {}, false
				}
				if slot.read_err_fallback && is_length {
					return {}, false
				}
			}

			if is_length {
				for k in 0 ..< wave_n {
					slot := &slots[k]
					res.records += slot.records
					if slot.err != .None {
						if slot.err == .Tainted && (opts.rerun_whole_on_taint || dec.rerun_safe) {
							return spine_fallback_whole(dec, src, opts, reran = true), true
						}
						res.err, res.tainted = slot.err, slot.tainted
						return res, true
					}
					total_count += slot.item_count
				}
				continue
			}

			// `.Stream`: emit wave chunks in deterministic order.
			for k in 0 ..< wave_n {
				slot := &slots[k]
				res.records += slot.records
				if opts.coalesce_emit {
					if len(slot.out_buf) > 0 {
						if !emit_bytes(opts.emit, slot.out_buf[:]) {
							res.err = .Stopped
							return res, true
						}
						res.emitted += slot.emitted_items
					}
				} else {
					for m in 0 ..< len(slot.offs) {
						if !emit_bytes(opts.emit, slot.out_buf[slot.offs[m]:][:slot.lens[m]]) {
							res.err = .Stopped
							return res, true
						}
						res.emitted += 1
					}
				}
				if slot.read_err_fallback {
					res.records += 1
					res.bad_records += 1
					res.err = .No_Memory if is_alloc_err(slot.read_err) else .Read_Error
					res.read_err = slot.read_err
					return res, true
				}
				if slot.err != .None {
					if slot.err == .Tainted && res.emitted == 0 && (opts.rerun_whole_on_taint || dec.rerun_safe) {
						return spine_fallback_whole(dec, src, opts, reran = true), true
					}
					res.err, res.read_err, res.write_err = slot.err, slot.read_err, slot.write_err
					res.tainted ||= slot.tainted
					return res, true
				}
			}
		}
		if is_length {
			finish_spine_length(total_count, opts, &res)
		}
		return res, true
	}

	// `.Collect` / `.Reduce`: evaluate all parts then gather in deterministic order.
	tape.fan_each(opts.runner, np, run_part, &job)

	for &slot in slots {
		if slot.err == .No_Memory {
			return {err = .No_Memory, read_err = slot.read_err}, true
		}
		if slot.read_err_fallback {
			return {}, false
		}
	}

	total_items := 0
	for &slot in slots {
		res.records += slot.records
		if slot.err != .None {
			if slot.err == .Tainted && (opts.rerun_whole_on_taint || dec.rerun_safe) {
				return spine_fallback_whole(dec, src, opts, reran = true), true
			}
			res.err, res.tainted = slot.err, slot.tainted
			return res, true
		}
		if !collect_compact {
			total_items += len(slot.offs)
		}
	}
	if collect_compact {
		open_b, comma_b, close_nl := [1]u8{'['}, [1]u8{','}, [2]u8{']', '\n'}
		if !emit_bytes(opts.emit, open_b[:]) {
			res.err = .Stopped
			return res, true
		}
		need_sep := false
		for &slot in slots {
			if slot.item_count == 0 {
				continue
			}
			if (need_sep && !emit_bytes(opts.emit, comma_b[:])) || (len(slot.out_buf) > 0 && !emit_bytes(opts.emit, slot.out_buf[:])) {
				res.err = .Stopped
				return res, true
			}
			need_sep = true
		}
		if !emit_bytes(opts.emit, close_nl[:]) {
			res.err = .Stopped
			return res, true
		}
		res.emitted = 1
		return res, true
	}

	item_outputs, io_err := make([][]u8, total_items, opts.allocator)
	if io_err != nil {
		res.err, res.read_err = .No_Memory, io_err
		return res, true
	}
	defer delete(item_outputs, opts.allocator)
	idx := 0
	for &slot in slots {
		for k in 0 ..< len(slot.offs) {
			item_outputs[idx] = slot.out_buf[slot.offs[k]:][:slot.lens[k]]
			idx += 1
		}
	}
	finish_spine_gather(dec, src, item_outputs, gather_cb, opts, &res)
	return res, true
}
