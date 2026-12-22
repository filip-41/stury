package query

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// Freestanding UTF-8 substring/token fuzzy scorer and UTF-8-safe snippet extractor for `stury db search`.
//
// Invariants:
// - `freestanding_wasm32` clean: zero `core:os`, zero `context.temp_allocator`, zero mutable globals.
// - Unbounded haystack length: streams UTF-8 runes with O(|query|) working space.
// - Deterministic tier ordering (higher = better):
//   Exact match (10_000+) > exact whole-word substring (8_600..9_300) > word/token prefix (7_600..8_300)
//   > mid-word exact substring (6_600..7_250) > multi-token prefix (6_000..6_500)
//   > bounded-window Damerau-Levenshtein edit distance (4_000..5_900)
//   > ordered subsequence with consecutive-run & word-boundary bonuses (500..3_800).

STORE_FUZZY_DEFAULT_SNIPPET_RUNES :: 80

@(private = "file")
FUZZY_STACK_Q_CAP :: 64
@(private = "file")
FUZZY_MAX_TOKENS :: 8
@(private = "file")
FUZZY_MAX_SUBSEQ_STARTS :: 16

Store_Fuzzy_Match :: struct {
	matched:  bool,
	score:    i32,
	match_lo: int,
	match_hi: int,
}

store_fuzzy_is_sep :: proc(r: rune) -> bool {
	if r <= ' ' || unicode.is_space(r) {
		return true
	}
	switch r {
	case '_', '-', '/', '\\', '.', ':', ',', ';', '!', '?', '(', ')', '[', ']', '{', '}', '"', '\'', '=', '+', '*', '&', '|', '<', '>', '@', '#', '$', '%', '^', '~':
		return true
	}
	return false
}

@(private = "file")
fuzzy_is_sep :: #force_inline proc(r: rune) -> bool {
	return store_fuzzy_is_sep(r)
}

@(private = "file")
fuzzy_is_word_start :: #force_inline proc(has_prev: bool, prev_raw, cur_raw: rune) -> bool {
	if !has_prev {
		return true
	}
	if fuzzy_is_sep(prev_raw) && !fuzzy_is_sep(cur_raw) {
		return true
	}
	return unicode.is_lower(prev_raw) && unicode.is_upper(cur_raw)
}

@(private = "file")
fuzzy_is_word_end :: #force_inline proc(has_next: bool, cur_raw, next_raw: rune) -> bool {
	if !has_next {
		return true
	}
	if fuzzy_is_sep(next_raw) && !fuzzy_is_sep(cur_raw) {
		return true
	}
	return unicode.is_lower(cur_raw) && unicode.is_upper(next_raw)
}

@(private = "file")
decode_next_rune :: #force_inline proc "contextless" (s: string, pos: int) -> (r: rune, width: int, ok: bool) {
	if pos >= len(s) {
		return 0, 0, false
	}
	r, width = utf8.decode_rune_in_string(s[pos:])
	if width <= 0 {
		width = 1
	}
	return r, width, true
}

@(private = "file")
fuzzy_max_edit_dist :: #force_inline proc "contextless" (qlen: int) -> u16 {
	if qlen < 3 { return 0 }
	if qlen <= 5 { return 1 }
	if qlen <= 10 { return 2 }
	return 3
}

// Checks multi-token prefix match (e.g. `"conn time"` matching `"connection timeout"`).
@(private = "file")
fuzzy_match_multi_token_prefix :: proc(q_folded: []rune, haystack: string) -> Store_Fuzzy_Match {
	if len(q_folded) > FUZZY_STACK_Q_CAP {
		return {}
	}
	Tok_Span :: struct { lo, hi: int }
	toks: [FUZZY_MAX_TOKENS]Tok_Span
	ntoks := 0
	in_tok := false
	cur_lo := 0
	for r, i in q_folded {
		if fuzzy_is_sep(r) {
			if in_tok {
				if ntoks >= FUZZY_MAX_TOKENS {
					return {}
				}
				toks[ntoks] = {cur_lo, i}
				ntoks += 1
				in_tok = false
			}
		} else if !in_tok {
			cur_lo = i
			in_tok = true
		}
	}
	if in_tok {
		if ntoks >= FUZZY_MAX_TOKENS {
			return {}
		}
		toks[ntoks] = {cur_lo, len(q_folded)}
		ntoks += 1
	}
	if ntoks < 2 {
		return {}
	}

	ti := 0
	first_lo := -1
	last_hi := 0
	pos := 0
	has_prev := false
	prev_raw := rune(0)
	rune_idx := 0
	first_rune := 0

	for pos < len(haystack) && ti < ntoks {
		r, w, ok := decode_next_rune(haystack, pos)
		if !ok { break }
		if !fuzzy_is_sep(r) && fuzzy_is_word_start(has_prev, prev_raw, r) {
			tok := q_folded[toks[ti].lo : toks[ti].hi]
			p := pos
			matched := true
			for tr in tok {
				hr, hw, hok := decode_next_rune(haystack, p)
				if !hok || unicode.to_lower(hr) != tr {
					matched = false
					break
				}
				p += hw
			}
			if matched {
				if first_lo < 0 {
					first_lo = pos
					first_rune = rune_idx
				}
				last_hi = p
				ti += 1
				// Advance past matched prefix so each query token matches a distinct token.
				for pos < p {
					ar, aw, aok := decode_next_rune(haystack, pos)
					if !aok { break }
					prev_raw = ar
					has_prev = true
					pos += aw
					rune_idx += 1
				}
				continue
			}
		}
		prev_raw = r
		has_prev = true
		pos += w
		rune_idx += 1
	}

	if ti == ntoks && first_lo >= 0 && last_hi > first_lo {
		score := i32(6_400) - min(i32(first_rune), 300)
		if first_lo == 0 {
			score += 100
		}
		return {matched = true, score = score, match_lo = first_lo, match_hi = last_hi}
	}
	return {}
}

// Streaming semi-global Optimal String Alignment (Damerau-Levenshtein with adjacent transpositions)
// over unbounded UTF-8 haystacks using O(|query|) stack space.
@(private = "file")
fuzzy_match_damerau_window :: proc(q_folded: []rune, haystack: string) -> Store_Fuzzy_Match {
	qlen := len(q_folded)
	max_d := fuzzy_max_edit_dist(qlen)
	if max_d == 0 || qlen > FUZZY_STACK_Q_CAP {
		return {}
	}

	INF :: u16(0x3FFF)
	rows_cost: [3][FUZZY_STACK_Q_CAP + 1]u16
	rows_start: [3][FUZZY_STACK_Q_CAP + 1]int
	rows_wb: [3][FUZZY_STACK_Q_CAP + 1]bool
	r_prev2, r_prev, r_cur := 0, 1, 2

	for j in 0 ..= qlen {
		rows_cost[r_prev][j] = u16(j)
		rows_cost[r_prev2][j] = INF
		rows_start[r_prev][j] = 0
		rows_wb[r_prev][j] = true
	}

	best := Store_Fuzzy_Match{}
	pos := 0
	has_prev := false
	prev_raw := rune(0)
	prev_low := rune(0)
	prev_b_lo := 0
	prev_is_wb := true
	rune_idx := 0

	for pos < len(haystack) {
		r, w, ok := decode_next_rune(haystack, pos)
		if !ok { break }
		b_lo := pos
		b_hi := pos + w
		low := unicode.to_lower(r)
		is_wb := fuzzy_is_word_start(has_prev, prev_raw, r)

		// Peek next rune for word-end bonus and next-rune word-start flag.
		next_raw, _, has_next := decode_next_rune(haystack, b_hi)
		end_wb := fuzzy_is_word_end(has_next, r, next_raw)

		prev2 := &rows_cost[r_prev2]
		prev := &rows_cost[r_prev]
		cur := &rows_cost[r_cur]
		prev2_start := &rows_start[r_prev2]
		prev_start := &rows_start[r_prev]
		cur_start := &rows_start[r_cur]
		prev2_wb := &rows_wb[r_prev2]
		prev_wb := &rows_wb[r_prev]
		cur_wb := &rows_wb[r_cur]

		// Free match start at current rune `b_lo`.
		prev[0] = 0
		prev_start[0] = b_lo
		prev_wb[0] = is_wb
		if has_prev {
			prev2[0] = 0
			prev2_start[0] = prev_b_lo
			prev2_wb[0] = prev_is_wb
		}
		cur[0] = 0
		cur_start[0] = b_hi
		cur_wb[0] = has_next && fuzzy_is_word_start(true, r, next_raw)

		better :: #force_inline proc "contextless" (
			cand_c: u16, cand_s: int, cand_wb: bool,
			best_c: u16, best_s: int, best_wb: bool,
		) -> bool {
			if cand_c != best_c { return cand_c < best_c }
			if cand_wb != best_wb { return cand_wb }
			return cand_s > best_s
		}

		for j in 1 ..= qlen {
			sub_cost := u16(0) if low == q_folded[j - 1] else u16(1)
			bc := prev[j - 1] + sub_cost
			bs := prev_start[j - 1]
			bwb := prev_wb[j - 1]

			// Deletion from haystack (advance haystack, stay at query j).
			dc := prev[j] + 1
			if better(dc, prev_start[j], prev_wb[j], bc, bs, bwb) {
				bc, bs, bwb = dc, prev_start[j], prev_wb[j]
			}
			// Insertion into haystack (advance query, stay at haystack i).
			ic := cur[j - 1] + 1
			if better(ic, cur_start[j - 1], cur_wb[j - 1], bc, bs, bwb) {
				bc, bs, bwb = ic, cur_start[j - 1], cur_wb[j - 1]
			}
			// Adjacent transposition (OSA).
			if has_prev && j >= 2 && low == q_folded[j - 2] && prev_low == q_folded[j - 1] {
				tc := prev2[j - 2] + 1
				if better(tc, prev2_start[j - 2], prev2_wb[j - 2], bc, bs, bwb) {
					bc, bs, bwb = tc, prev2_start[j - 2], prev2_wb[j - 2]
				}
			}

			cur[j] = min(bc, INF)
			cur_start[j] = bs
			cur_wb[j] = bwb
		}

		d := cur[qlen]
		if d > 0 && d <= max_d && cur_start[qlen] < b_hi {
			score := i32(5_400) - i32(d) * 500
			if cur_wb[qlen] { score += 300 }
			if end_wb { score += 200 }
			if cur_start[qlen] == 0 { score += 50 }
			score -= min(i32(rune_idx), 250)
			if score < 4_000 { score = 4_000 }
			if !best.matched || score > best.score || (score == best.score && cur_start[qlen] < best.match_lo) {
				best = {
					matched  = true,
					score    = score,
					match_lo = cur_start[qlen],
					match_hi = b_hi,
				}
			}
		}

		// Rotate 3 DP rows in O(1) without copying arrays.
		r_prev2, r_prev, r_cur = r_prev, r_cur, r_prev2

		prev_raw = r
		prev_low = low
		prev_b_lo = b_lo
		prev_is_wb = is_wb
		has_prev = true
		pos = b_hi
		rune_idx += 1
	}

	return best
}

// Ordered subsequence match with consecutive-run and word-boundary bonuses.
@(private = "file")
fuzzy_match_subsequence :: proc(q_folded: []rune, haystack: string) -> Store_Fuzzy_Match {
	qlen := len(q_folded)
	if qlen == 0 {
		return {}
	}
	// Collect up to FUZZY_MAX_SUBSEQ_STARTS candidate occurrences of q_folded[0] (preferring word starts).
	Start_Pos :: struct {
		byte_pos: int,
		rune_idx: int,
		has_prev: bool,
		prev_raw: rune,
		is_wb:    bool,
	}
	wb_starts: [FUZZY_MAX_SUBSEQ_STARTS]Start_Pos
	n_wb := 0
	other_starts: [FUZZY_MAX_SUBSEQ_STARTS]Start_Pos
	n_other := 0

	// Fast feasibility check + start collection in one pass.
	qi := 0
	pos := 0
	has_prev := false
	prev_raw := rune(0)
	rune_idx := 0
	for pos < len(haystack) {
		r, w, ok := decode_next_rune(haystack, pos)
		if !ok { break }
		low := unicode.to_lower(r)
		if low == q_folded[0] {
			wb := fuzzy_is_word_start(has_prev, prev_raw, r)
			sp := Start_Pos{byte_pos = pos, rune_idx = rune_idx, has_prev = has_prev, prev_raw = prev_raw, is_wb = wb}
			if wb && n_wb < FUZZY_MAX_SUBSEQ_STARTS {
				wb_starts[n_wb] = sp
				n_wb += 1
			} else if !wb && n_other < FUZZY_MAX_SUBSEQ_STARTS {
				other_starts[n_other] = sp
				n_other += 1
			}
		}
		if qi < qlen && low == q_folded[qi] {
			qi += 1
		}
		prev_raw = r
		has_prev = true
		pos += w
		rune_idx += 1
	}
	if qi < qlen {
		return {}
	}

	eval_from :: proc(q_folded: []rune, haystack: string, sp: Start_Pos) -> Store_Fuzzy_Match {
		qlen := len(q_folded)
		pos := sp.byte_pos
		hp := sp.has_prev
		pr := sp.prev_raw
		r_idx := sp.rune_idx
		qi := 0
		last_match_r := -2
		consec := i32(0)
		wb_hits := i32(0)
		end_byte := sp.byte_pos
		end_r := sp.rune_idx

		for pos < len(haystack) && qi < qlen {
			r, w, ok := decode_next_rune(haystack, pos)
			if !ok { break }
			low := unicode.to_lower(r)
			if low == q_folded[qi] {
				if r_idx == last_match_r + 1 {
					consec += 1
				}
				if fuzzy_is_word_start(hp, pr, r) {
					wb_hits += 1
				}
				last_match_r = r_idx
				end_byte = pos + w
				end_r = r_idx
				qi += 1
			}
			pr = r
			hp = true
			pos += w
			r_idx += 1
		}
		if qi < qlen {
			return {}
		}
		span_runes := (end_r - sp.rune_idx) + 1
		gap_pen := min(i32(max(span_runes - qlen, 0)) * 20, 600)
		pos_pen := min(i32(sp.rune_idx) * 2, 200)
		score := i32(1_500) + min(consec * 120, 1_200) + min(wb_hits * 150, 1_050) - gap_pen - pos_pen
		if score < 500 { score = 500 }
		if score > 3_800 { score = 3_800 }
		return {matched = true, score = score, match_lo = sp.byte_pos, match_hi = end_byte}
	}

	best := Store_Fuzzy_Match{}
	for i in 0 ..< n_wb {
		m := eval_from(q_folded, haystack, wb_starts[i])
		if m.matched && (!best.matched || m.score > best.score) {
			best = m
		}
	}
	limit_other := min(n_other, max(FUZZY_MAX_SUBSEQ_STARTS - n_wb, 4))
	for i in 0 ..< limit_other {
		m := eval_from(q_folded, haystack, other_starts[i])
		if m.matched && (!best.matched || m.score > best.score) {
			best = m
		}
	}
	return best
}

// Scores how well `query_str` matches `haystack` (UTF-8 case-folded, unbounded haystack length).
// Returns `matched = false` if no tier matches.
@(require_results)
store_fuzzy_score :: proc(query_str, haystack: string, allocator := context.allocator) -> Store_Fuzzy_Match {
	if len(query_str) == 0 || len(haystack) == 0 {
		return {}
	}

	// Decode case-folded query runes (stack buffer for <= 64 runes, heap fallback for longer queries).
	q_stack: [FUZZY_STACK_Q_CAP]rune
	q_dyn: [dynamic]rune
	q_dyn.allocator = allocator
	defer delete(q_dyn)

	q_len := 0
	qpos := 0
	for qpos < len(query_str) {
		r, w, ok := decode_next_rune(query_str, qpos)
		if !ok { break }
		lr := unicode.to_lower(r)
		if q_len < FUZZY_STACK_Q_CAP {
			q_stack[q_len] = lr
		} else {
			if len(q_dyn) == 0 {
				if _, aerr := append(&q_dyn, ..q_stack[:]); aerr != nil {
					return {}
				}
			}
			if _, aerr := append(&q_dyn, lr); aerr != nil {
				return {}
			}
		}
		q_len += 1
		qpos += w
	}
	if q_len == 0 {
		return {}
	}
	q_folded := q_stack[:q_len] if len(q_dyn) == 0 else q_dyn[:]

	// Build KMP failure table for linear-time exact & substring scanning over unbounded haystacks.
	lps_stack: [FUZZY_STACK_Q_CAP]i32
	lps_heap: []i32
	lps: []i32
	if q_len <= FUZZY_STACK_Q_CAP {
		lps = lps_stack[:q_len]
	} else {
		var_lps, lerr := make([]i32, q_len, allocator)
		if lerr != nil {
			return {}
		}
		lps_heap = var_lps
		lps = var_lps
	}
	defer if len(lps_heap) > 0 { delete(lps_heap, allocator) }

	lps[0] = 0
	for i, k := 1, i32(0); i < q_len; {
		if q_folded[i] == q_folded[k] {
			k += 1
			lps[i] = k
			i += 1
		} else if k > 0 {
			k = lps[k - 1]
		} else {
			lps[i] = 0
			i += 1
		}
	}

	// Ring buffer tracking the last `q_len` haystack runes' byte starts and word-boundary flags.
	Ring_Info :: struct {
		byte_lo: int,
		is_wb:   bool,
	}
	ring_stack: [FUZZY_STACK_Q_CAP]Ring_Info
	ring_heap: []Ring_Info
	ring: []Ring_Info
	if q_len <= FUZZY_STACK_Q_CAP {
		ring = ring_stack[:q_len]
	} else {
		var_r, rerr := make([]Ring_Info, q_len, allocator)
		if rerr != nil {
			return {}
		}
		ring_heap = var_r
		ring = var_r
	}
	defer if len(ring_heap) > 0 { delete(ring_heap, allocator) }

	// Single linear pass: checks exact match AND all exact substring occurrences via KMP.
	best_sub := Store_Fuzzy_Match{}
	exact_so_far := true
	h_runes := 0
	pos := 0
	has_prev := false
	prev_raw := rune(0)
	kmp_j := 0

	for pos < len(haystack) {
		r, w, ok := decode_next_rune(haystack, pos)
		if !ok { break }
		b_lo := pos
		b_hi := pos + w
		low := unicode.to_lower(r)
		is_wb := fuzzy_is_word_start(has_prev, prev_raw, r)

		if exact_so_far {
			if h_runes >= q_len || low != q_folded[h_runes] {
				exact_so_far = false
			}
		}

		ring[h_runes % q_len] = {byte_lo = b_lo, is_wb = is_wb}

		for kmp_j > 0 && low != q_folded[kmp_j] {
			kmp_j = int(lps[kmp_j - 1])
		}
		if low == q_folded[kmp_j] {
			kmp_j += 1
		}
		if kmp_j == q_len {
			start_r := h_runes - q_len + 1
			si := ring[start_r % q_len]
			next_raw, _, has_next := decode_next_rune(haystack, b_hi)
			end_wb := fuzzy_is_word_end(has_next, r, next_raw)
			exact_case := haystack[si.byte_lo:b_hi] == query_str

			score: i32
			if si.is_wb && end_wb {
				score = 9_000
				if si.byte_lo == 0 { score += 200 }
			} else if si.is_wb {
				score = 8_000
				if si.byte_lo == 0 { score += 200 }
			} else {
				score = 7_000
				if end_wb { score += 150 }
			}
			if exact_case { score += 100 }
			score -= min(i32(start_r), 250)

			if !best_sub.matched || score > best_sub.score {
				best_sub = {
					matched  = true,
					score    = score,
					match_lo = si.byte_lo,
					match_hi = b_hi,
				}
			}
			kmp_j = int(lps[kmp_j - 1])
		}

		prev_raw = r
		has_prev = true
		pos = b_hi
		h_runes += 1
	}

	// Tier 5: Exact case-folded match.
	if exact_so_far && h_runes == q_len {
		score := i32(10_000) + (200 if haystack == query_str else 0)
		return {matched = true, score = score, match_lo = 0, match_hi = len(haystack)}
	}

	// Tier 4 / 3: Exact substring (whole-word > word prefix > mid-word), adjusted gently by excess haystack length.
	if best_sub.matched {
		extra := max(h_runes - q_len, 0)
		best_sub.score -= min(i32(extra), 150)
		return best_sub
	}

	// Tier 3b: Multi-token prefix match.
	if mt := fuzzy_match_multi_token_prefix(q_folded, haystack); mt.matched {
		return mt
	}

	// Tier 2: Bounded-window Damerau-Levenshtein edit distance on UTF-8 runes.
	if dl := fuzzy_match_damerau_window(q_folded, haystack); dl.matched {
		return dl
	}

	// Tier 1: Ordered subsequence match with consecutive-run & word-boundary bonuses.
	return fuzzy_match_subsequence(q_folded, haystack)
}

// Extracts a UTF-8-safe snippet around `[match_lo, match_hi)` bounded to `max_runes` runes,
// truncating cleanly on rune boundaries and adding `...` where clipped.
@(require_results)
store_fuzzy_snippet :: proc(
	haystack: string,
	match_lo, match_hi: int,
	max_runes := STORE_FUZZY_DEFAULT_SNIPPET_RUNES,
	allocator := context.allocator,
) -> (snippet: string, ok: bool) {
	if len(haystack) == 0 {
		return "", true
	}
	lim := max_runes if max_runes > 0 else STORE_FUZZY_DEFAULT_SNIPPET_RUNES

	// Clamp `[match_lo, match_hi]` to valid byte bounds and rune boundaries.
	lo := clamp(match_lo, 0, len(haystack))
	hi := clamp(match_hi, lo, len(haystack))
	for lo > 0 && lo < len(haystack) && (haystack[lo] & 0xC0) == 0x80 {
		lo -= 1
	}
	for hi < len(haystack) && (haystack[hi] & 0xC0) == 0x80 {
		hi += 1
	}

	// Fast check: count runes up to `lim + 1` to avoid slicing when already within budget.
	total := 0
	p := 0
	for p < len(haystack) && total <= lim {
		_, w, rok := decode_next_rune(haystack, p)
		if !rok { break }
		p += w
		total += 1
	}
	if total <= lim {
		cl, cerr := strings.clone(haystack, allocator)
		return cl, cerr == nil
	}

	// Count runes inside the match span (clamped to `lim`).
	match_runes := 0
	mp := lo
	for mp < hi && match_runes < lim {
		_, w, rok := decode_next_rune(haystack, mp)
		if !rok { break }
		mp += w
		match_runes += 1
	}
	context_runes := max(lim - match_runes, 0)
	left_want := context_runes / 2

	// Walk backward from `lo` by up to `left_want` runes.
	win_lo := lo
	left_taken := 0
	for win_lo > 0 && left_taken < left_want {
		_, w := utf8.decode_last_rune_in_string(haystack[:win_lo])
		if w <= 0 { w = 1 }
		win_lo -= w
		left_taken += 1
	}

	// Walk forward from `win_lo` for up to `lim` total runes.
	win_hi := win_lo
	taken := 0
	for win_hi < len(haystack) && taken < lim {
		_, w, rok := decode_next_rune(haystack, win_hi)
		if !rok { break }
		win_hi += w
		taken += 1
	}

	// If we hit the end of `haystack` with unused budget, extend `win_lo` further left.
	for win_lo > 0 && taken < lim {
		_, w := utf8.decode_last_rune_in_string(haystack[:win_lo])
		if w <= 0 { w = 1 }
		win_lo -= w
		taken += 1
	}

	need_pre := win_lo > 0
	need_suf := win_hi < len(haystack)
	out_len := (win_hi - win_lo) + (3 if need_pre else 0) + (3 if need_suf else 0)
	buf, berr := make([]u8, out_len, allocator)
	if berr != nil {
		return "", false
	}
	off := 0
	if need_pre {
		copy(buf[off:], "...")
		off += 3
	}
	copy(buf[off:], haystack[win_lo:win_hi])
	off += win_hi - win_lo
	if need_suf {
		copy(buf[off:], "...")
	}
	return string(buf), true
}
