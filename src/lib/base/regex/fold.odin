#+private
package regex

// Simple case folding, and the multi-character folds that a (?i) character or class also matches.

import "core:slice"

// The rune `r`'s case-fold class as one rune, so two runes fold alike when their classes are the same rune.
fold :: proc(r: rune) -> rune {
	if r < 0x80 {
		return r + 32 if r >= 'A' && r <= 'Z' else r
	}
	f, ok := fold_entry(r)
	return rune(f & (1 << FOLD_BITS - 1)) if ok else r
}

// The next rune of those `r` folds alike with, cycling back to `r` after the last. Returns `r` when it folds alone.
fold_next :: proc(r: rune) -> rune {
	f, ok := fold_entry(r)
	return rune(f >> FOLD_BITS & (1 << FOLD_BITS - 1)) if ok else r
}

// The two or three runes, folded, that (?i) matches `r` to besides those it folds alike with.
@(private = "file")
multi_fold :: proc(r: rune) -> (runes: []u32, ok: bool) {
	k := slice.binary_search_by(MULTI_FOLDS, u32(fold(r)), proc(f: [4]u32, c: u32) -> slice.Ordering {
		return slice.cmp(f[0], c)
	}) or_return
	return MULTI_FOLDS[k][1:3 if MULTI_FOLDS[k][3] == 0 else 4], true
}

// Finds the longest prefix (3 runes before 2) of `runes` whose folded runes match a `MULTI_FOLDS` entry.
// Every pair of code points sharing a RHS in `MULTI_FOLDS` (e.g. `ß` and `ẞ` -> `ss`) lies in the same
// simple-fold orbit (`fold_next`), so returning either with `fold = true` matches both.
@(private = "file")
unfold :: proc(runes: []rune) -> (r: rune, width: int) {
	folded: [3]u32
	for x, i in runes { folded[i] = u32(fold(x)) }
	for &f in MULTI_FOLDS {
		if f[1] != folded[0] || f[2] != folded[1] { continue }
		if f[3] == 0 {
			if width == 0 { r, width = rune(f[0]), 2 }
		} else if len(runes) == 3 && f[3] == folded[2] {
			return rune(f[0]), 3
		}
	}
	return
}

@(private = "file")
fold_entry :: proc(r: rune) -> (f: u64, ok: bool) {
	k := slice.binary_search_by(FOLDS, u64(u32(r)), fold_order) or_return
	return FOLDS[k], true
}

// Orders an entry of FOLDS against a character by the character it holds.
fold_order :: proc(f: u64, c: u64) -> slice.Ordering {
	return slice.cmp(f >> (2 * FOLD_BITS), c)
}

// Whether `r` folds alike with other runes and `r` or one of them is 0x80 or above.
// The only ASCII runes with non-ASCII fold partners in Unicode are K/k (U+212A) and S/s (U+017F).
folds_outside :: proc(r: rune) -> bool {
	if r < 0x80 {
		return r | 0x20 == 'k' || r | 0x20 == 's'
	}
	_, ok := fold_entry(r)
	return ok
}

// Oniguruma's multi-character case folds (expand_case_fold_string, and a class's strings): under (?i) a character
// that folds to two or three (ß to ss) also matches them. Two or three characters of a run that fold to those (ss)
// also match the one character, three tried before two and the run going on past them, and a class not negated
// matches, after its one character, the strings its characters fold to. In a look-behind's body only the classes have
// them, as Oniguruma's parser gives them. Recursion depth is bounded by `MAX_PARSE_DEPTH`; on OOM the partially
// rewritten tree is discarded by the caller's `gate_ok()` check.
expand_folds :: proc(n: ^Node, behind := false) -> ^Node {
	if !gate_ok() { return n }
	#partial switch n.kind {
	case .Look:
		if n.look == .Behind || n.look == .Not_Behind {
			n.kids[0] = expand_folds(n.kids[0], true)
			return n
		}
	case .Char:
		if n.fold && !behind && n.r >= rune(MULTI_FOLDS[0][0]) {
			if runes, ok := multi_fold(n.r); ok {
				fs := fold_string(runes)
				if fs == nil { return n }
				alt := new_node(.Alt, n, fs)
				if alt == nil { return n }
				alt.fold = true
				return alt
			}
		}
		return n
	case .Class:
		if !n.class.fold || n.class.negated { return n }
		if len(n.class.props) == 0 && (len(n.class.ranges) == 0 || n.class.ranges[len(n.class.ranges) - 1][1] < rune(MULTI_FOLDS[0][0])) {
			return n
		}
		alt: ^Node
		for &f in MULTI_FOLDS {
			if !gate_ok() { return alt if alt != nil else n }
			c := rune(f[0])
			// MULTI_FOLDS stores only canonical entries, covering every distinct RHS without duplicates.
			if !class_match_slow(n.class, c) { continue }
			if alt == nil {
				if alt = new_node(.Alt, n); alt == nil { return n }
			}
			if fs := fold_string(f[1:3 if f[3] == 0 else 4]); fs != nil { append(&alt.kids, fs) }
		}
		return alt if alt != nil else n
	case .Cat:
		if behind { break }
		w := 0
		for i := 0; i < len(n.kids); {
			if !gate_ok() { return n }
			runes: [3]rune
			run := 0
			for i + run < len(n.kids) && run < 3 && n.kids[i + run].kind == .Char && n.kids[i + run].fold {
				runes[run] = n.kids[i + run].r
				run += 1
			}
			r, width := rune(0), 0
			if run >= 2 { r, width = unfold(runes[:run]) }
			if width > 0 {
				one := new_node(.Char)
				if one == nil { return n }
				one.r, one.fold = r, true
				cat := new_node(.Cat, ..n.kids[i:i + width])
				alt := new_node(.Alt, cat, one) if cat != nil else nil
				if alt == nil { return n }
				alt.fold = true
				n.kids[w] = alt
				w, i = w + 1, i + width
				continue
			}
			n.kids[w] = expand_folds(n.kids[i])
			w, i = w + 1, i + 1
		}
		resize(&n.kids, w)
		return n
	}
	for &k in n.kids { k = expand_folds(k, behind) }
	return n
}

@(private = "file")
fold_string :: proc(runes: []u32) -> ^Node {
	n := new_node(.Cat)
	if n == nil { return nil }
	for r in runes {
		k := new_node(.Char)
		if k == nil { return nil }
		k.r, k.fold = rune(r), true
		append(&n.kids, k)
	}
	return n if gate_ok() else nil
}
