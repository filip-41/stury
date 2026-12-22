package spell

// Iterative linear-time gitignore(5)-style glob matcher (`*`, `?`, `[...]`, `**`, `\` escapes,
// leading `!` negation, trailing `/` dir-only, leading/internal `/` anchoring).
// Shared across `cli` directory walking, `lib/query`, and `stury db` filtering.

Glob :: struct {
	pattern:  string,
	negated:  bool,
	dir_only: bool,
	anchored: bool,
}

@(optimization_mode = "favor_size")
glob_of :: proc "contextless" (text: string) -> (g: Glob) {
	p := text
	if len(p) > 0 && p[0] == '!' {
		g.negated = true
		p = p[1:]
	}
	if len(p) > 1 && p[len(p) - 1] == '/' {
		g.dir_only = true
		p = p[:len(p) - 1]
	}
	for i in 0 ..< len(p) {
		if p[i] == '/' {
			g.anchored = true
			break
		}
	}
	if len(p) > 0 && p[0] == '/' {
		p = p[1:]
	}
	g.pattern = p
	return g
}

@(optimization_mode = "favor_size")
glob_matches :: proc "contextless" (g: Glob, rel: string, dir := false, ignore_case := false) -> bool {
	if g.pattern == "" {
		return false
	}
	if g.dir_only && !dir {
		return false
	}
	target := rel
	if !g.anchored {
		last_slash := -1
		for i := len(rel) - 1; i >= 0; i -= 1 {
			if rel[i] == '/' {
				last_slash = i
				break
			}
		}
		target = rel[last_slash + 1:]
	}
	return glob_match(g.pattern, target, ignore_case)
}

// Evaluates a list of glob patterns using gitignore / CLI last-match-wins semantics:
// if any positive (non-negated) pattern is present, unmatched paths are excluded;
// if only negated patterns are present, unmatched paths are included.
@(optimization_mode = "favor_size")
glob_list_matches :: proc "contextless" (globs: []Glob, rel: string, dir := false, ignore_case := false) -> bool {
	if len(globs) == 0 {
		return true
	}
	has_pos := false
	for g in globs {
		if g.pattern != "" && !g.negated {
			has_pos = true
			break
		}
	}
	#reverse for g in globs {
		if glob_matches(g, rel, dir, ignore_case) {
			return !g.negated
		}
	}
	return !has_pos
}

// Iterative worst-case linear-time glob matching (`*` within a segment, `**` across segments,
// `?`, `[...]` classes, and `\` literal escapes).
@(optimization_mode = "favor_size")
glob_match :: proc "contextless" (p, s: string, ignore_case := false) -> bool {
	pi, si := 0, 0
	seg := true
	star_p, star_s := -1, 0
	dstar_p, dstar_s := -1, 0
	for {
		if pi < len(p) {
			if seg && pi + 3 <= len(p) && p[pi] == '*' && p[pi + 1] == '*' && p[pi + 2] == '/' {
				for seg && pi + 3 <= len(p) && p[pi] == '*' && p[pi + 1] == '*' && p[pi + 2] == '/' {
					pi += 3
				}
				dstar_p, dstar_s = pi, si
				star_p = -1
				continue
			}
			if seg && p[pi:] == "**" {
				return true
			}
			if p[pi] == '*' {
				for pi + 1 < len(p) && p[pi + 1] == '*' {
					pi += 1
				}
				pi += 1
				star_p, star_s = pi, si
				seg = false
				continue
			}
			if si < len(s) {
				if p[pi] == '?' {
					if s[si] != '/' {
						pi += 1
						si += 1
						seg = false
						continue
					}
				} else if ce := glob_class_end(p[pi:]) if p[pi] == '[' else 0; ce > 0 {
					if s[si] != '/' && glob_class_match(p[pi:pi + ce], s[si], ignore_case) {
						pi += ce
						si += 1
						seg = false
						continue
					}
				} else {
					next_pi := pi + 1
					pc := p[pi]
					if pc == '\\' && next_pi < len(p) {
						pc = p[next_pi]
						next_pi += 1
					}
					sc := s[si]
					matched := (glob_fold_ascii(pc) == glob_fold_ascii(sc)) if ignore_case else (pc == sc)
					if matched {
						pi = next_pi
						si += 1
						seg = (pc == '/')
						continue
					}
				}
			}
		} else if si == len(s) {
			return true
		}

		if star_p >= 0 && star_s < len(s) && s[star_s] != '/' {
			star_s += 1
			pi, si = star_p, star_s
			seg = false
			continue
		}
		if dstar_p >= 0 && dstar_s < len(s) {
			rel := -1
			for k in dstar_s ..< len(s) {
				if s[k] == '/' {
					rel = k - dstar_s
					break
				}
			}
			if rel >= 0 {
				dstar_s += rel + 1
				pi, si = dstar_p, dstar_s
				star_p = -1
				seg = true
				continue
			}
		}
		return false
	}
}

@(private = "file")
glob_fold_ascii :: #force_inline proc "contextless" (c: byte) -> byte {
	return c + 32 if ('A' <= c && c <= 'Z') else c
}

// Length of a `[...]` class at the start of `p`, or 0 when unclosed.
// `!` or `^` after `[` negates the class; a literal `]` right after `[` or `[!` is a member.
@(optimization_mode = "favor_size")
glob_class_end :: proc "contextless" (p: string) -> int {
	if len(p) < 2 || p[0] != '[' {
		return 0
	}
	i := 1
	if i < len(p) && (p[i] == '!' || p[i] == '^') {
		i += 1
	}
	first := true
	for i < len(p) {
		if p[i] == ']' && !first {
			return i + 1
		}
		if p[i] == '\\' && i + 1 < len(p) {
			i += 2
		} else {
			i += 1
		}
		first = false
	}
	return 0
}

@(private = "file", optimization_mode = "favor_size")
glob_class_match :: proc "contextless" (p: string, c: byte, ignore_case: bool) -> bool {
	end := len(p) - 1
	negated := p[1] == '!' || p[1] == '^'
	in_class := false
	i := 1 + int(negated)
	for i < end {
		lo := p[i]
		if lo == '\\' && i + 1 < end {
			i += 1
			lo = p[i]
		}
		i += 1
		hi := lo
		if i + 1 < end && p[i] == '-' {
			i += 1
			hi = p[i]
			if hi == '\\' && i + 1 < end {
				i += 1
				hi = p[i]
			}
			i += 1
		}
		if lo > hi { continue }
		if lo <= c && c <= hi {
			in_class = true
		} else if ignore_case {
			fc := glob_fold_ascii(c)
			flo, fhi := glob_fold_ascii(lo), glob_fold_ascii(hi)
			if (flo <= fc && fc <= fhi) || (lo <= fc && fc <= hi) {
				in_class = true
			} else if 'a' <= fc && fc <= 'z' {
				uc := fc - 32
				if lo <= uc && uc <= hi {
					in_class = true
				}
			}
		}
	}
	return in_class != negated
}
