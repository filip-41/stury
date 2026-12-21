package spell

// Typo suggestions by bounded Damerau-Levenshtein distance.

@(private = "file")
EDIT_DIST_MAX_LEN :: 96

@(private = "file")
ascii_lower :: #force_inline proc "contextless" (c: u8) -> u8 {
	return c + ('a' - 'A') if (c >= 'A' && c <= 'Z') else c
}

// Bounded Damerau-Levenshtein edit distance (transpositions cost 1); returns `> 96` when either input exceeds 96 bytes.
@(private = "file")
damerau_levenshtein :: proc "contextless" (a, b: string, fold_case: bool) -> int {
	na, nb := len(a), len(b)
	if na == 0 { return nb }
	if nb == 0 { return na }
	if na > EDIT_DIST_MAX_LEN || nb > EDIT_DIST_MAX_LEN { return EDIT_DIST_MAX_LEN + 1 }
	prev2, prev1, curr: [EDIT_DIST_MAX_LEN + 1]u8
	for j in 0 ..= nb { prev1[j] = u8(j) }
	for i in 1 ..= na {
		curr[0] = u8(i)
		ca := ascii_lower(a[i - 1]) if fold_case else a[i - 1]
		ca_prev := (ascii_lower(a[i - 2]) if fold_case else a[i - 2]) if i > 1 else u8(0)
		for j in 1 ..= nb {
			cb := ascii_lower(b[j - 1]) if fold_case else b[j - 1]
			d := min(prev1[j] + 1, curr[j - 1] + 1, prev1[j - 1] + (0 if ca == cb else 1))
			if i > 1 && j > 1 {
				cb_prev := ascii_lower(b[j - 2]) if fold_case else b[j - 2]
				if ca == cb_prev && ca_prev == cb { d = min(d, prev2[j - 2] + 1) }
			}
			curr[j] = d
		}
		prev2, prev1 = prev1, curr
	}
	return int(prev1[nb])
}

// Evaluates whether `cand` is a closer Damerau-Levenshtein match to `key` than `(best, best_ci, best_cs)`
// within `max_dist`, updating `best_ci`/`best_cs` on improvement. Zero-alloc for streaming key scans.
did_you_mean_better :: proc "contextless" (key, cand, best: string, max_dist: int, best_ci, best_cs: ^int) -> bool {
	if len(key) == 0 || len(key) > EDIT_DIST_MAX_LEN || len(cand) == 0 || len(cand) > EDIT_DIST_MAX_LEN || abs(len(key) - len(cand)) > max_dist { return false }
	ci := damerau_levenshtein(key, cand, fold_case = true)
	if ci > max_dist || (best != "" && ci > best_ci^) { return false }
	cs := damerau_levenshtein(key, cand, fold_case = false)
	if best == "" || ci < best_ci^ || (ci == best_ci^ && (cs < best_cs^ || (cs == best_cs^ && cand < best))) {
		best_ci^, best_cs^ = ci, cs
		return true
	}
	return false
}

// Closest candidate to `key` under Damerau-Levenshtein distance, or `""` if none is close.
// When `max_dist <= 0`, uses a length-scaled threshold (1 for <=2, 2 for <=5, up to 3).
did_you_mean :: proc "contextless" (key: string, candidates: []string, max_dist := 0) -> string {
	if len(key) == 0 || len(candidates) == 0 || len(key) > EDIT_DIST_MAX_LEN { return "" }
	lim := max_dist if max_dist > 0 else (1 if len(key) <= 2 else (2 if len(key) <= 5 else min(3, len(key) / 2)))
	best, best_ci, best_cs := "", lim + 1, lim + 2
	for cand in candidates {
		if did_you_mean_better(key, cand, best, lim, &best_ci, &best_cs) { best = cand }
	}
	return best
}
