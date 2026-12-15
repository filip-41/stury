package cli

import "base:runtime"
import "core:strings"
import "stury:engine"

@(optimization_mode = "favor_size")
glob_of :: proc(text: string) -> (g: Glob) {
	p := text
	if strings.has_prefix(p, "!") {
		g.negated = true
		p = p[1:]
	}
	if len(p) > 1 && strings.has_suffix(p, "/") {
		g.dir_only = true
		p = p[:len(p) - 1]
	}
	g.anchored = strings.contains_rune(p, '/')
	g.pattern = strings.trim_prefix(p, "/")
	return g
}

@(optimization_mode = "favor_size")
glob_matches :: proc(g: Glob, rel: string, dir: bool, ignore_case := DEFAULT_IGNORE_CASE) -> bool {
	if g.pattern == "" {
		return false
	}
	if g.dir_only && !dir {
		return false
	}
	target := rel if g.anchored else rel[strings.last_index_byte(rel, '/') + 1:]
	return glob_match(g.pattern, target, ignore_case)
}

@(optimization_mode = "favor_size")
glob_match :: proc(p, s: string, ignore_case := DEFAULT_IGNORE_CASE) -> bool {
	pi, si := 0, 0
	seg := true
	star_p, star_s := -1, 0
	dstar_p, dstar_s := -1, 0
	for {
		if pi < len(p) {
			if seg && strings.has_prefix(p[pi:], "**/") {
				for seg && strings.has_prefix(p[pi:], "**/") {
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
				} else if ce := class_end(p[pi:]) if p[pi] == '[' else 0; ce > 0 {
					if s[si] != '/' && class_match(p[pi:], s[si], ignore_case) {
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
					matched := (fold_ascii(pc) == fold_ascii(sc)) if ignore_case else (pc == sc)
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
			if rel := strings.index_byte(s[dstar_s:], '/'); rel >= 0 {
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
fold_ascii :: #force_inline proc "contextless" (c: byte) -> byte {
	return c + 32 if ('A' <= c && c <= 'Z') else c
}

// Length of a `[...]` class at the start of `p`, or 0 when unclosed.
// `!` or `^` after `[` negates the class; a literal `]` right after `[` or `[!` is a member.
@(private = "file", optimization_mode = "favor_size")
class_end :: proc(p: string) -> int {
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
class_match :: proc(p: string, c: byte, ignore_case: bool) -> bool {
	end := class_end(p) - 1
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
		if lo <= c && c <= hi {
			in_class = true
		} else if ignore_case {
			fc := fold_ascii(c)
			flo, fhi := fold_ascii(lo), fold_ascii(hi)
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

@(private, optimization_mode = "favor_size")
glob_matches_dir_ancestor :: proc(g: Glob, rel: string, ignore_case: bool) -> bool {
	for i := 0; i < len(rel); i += 1 {
		if rel[i] == '/' && glob_matches(g, rel[:i], true, ignore_case) {
			return true
		}
	}
	return false
}

@(private, optimization_mode = "favor_size")
cfg_dir_excluded :: proc(excludes: []Glob, cfg_rel: string) -> bool {
	for g in excludes {
		if g.negated { return false }
	}
	for g in excludes {
		if glob_matches(g, cfg_rel, true, DEFAULT_IGNORE_CASE) {
			return true
		}
		if strings.has_suffix(g.pattern, "/**") {
			prefix := g.pattern[:len(g.pattern) - 3]
			pg := Glob{pattern = prefix, anchored = g.anchored}
			if glob_matches(pg, cfg_rel, true, DEFAULT_IGNORE_CASE) {
				return true
			}
		}
	}
	return false
}

@(private, optimization_mode = "favor_size")
cfg_file_excluded :: proc(excludes: []Glob, cfg_rel: string) -> bool {
	#reverse for g in excludes {
		if glob_matches(g, cfg_rel, false, DEFAULT_IGNORE_CASE) || (g.dir_only && glob_matches_dir_ancestor(g, cfg_rel, DEFAULT_IGNORE_CASE)) {
			return !g.negated
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
cfg_file_included :: proc(includes: []Glob, cfg_rel: string) -> bool {
	has_pos := false
	for g in includes {
		if !g.negated { has_pos = true; break }
	}
	#reverse for g in includes {
		if glob_matches(g, cfg_rel, false, DEFAULT_IGNORE_CASE) || (g.dir_only && glob_matches_dir_ancestor(g, cfg_rel, DEFAULT_IGNORE_CASE)) {
			return !g.negated
		}
	}
	return !has_pos
}

@(private, optimization_mode = "favor_size")
walk_cli_globs_allow :: proc(globs: []Glob, rel: string) -> bool {
	#reverse for g in globs {
		if glob_matches(g, rel, false, DEFAULT_IGNORE_CASE) {
			return !g.negated
		}
		if g.dir_only && !g.negated && glob_matches_dir_ancestor(g, rel, DEFAULT_IGNORE_CASE) {
			return true
		}
	}
	return false
}

@(private, optimization_mode = "favor_size")
walk_match_filter_rel :: proc(cfg: ^Project_Config, cfg_rel: string) -> (idx: int, ok: bool) {
	if cfg == nil || !cfg.loaded || cfg_rel == "" { return -1, false }
	#reverse for &fl, fi in cfg.filters {
		matched := false
		for g in fl.files {
			if glob_matches(g, cfg_rel, false, DEFAULT_IGNORE_CASE) || (g.dir_only && glob_matches_dir_ancestor(g, cfg_rel, DEFAULT_IGNORE_CASE)) {
				matched = true
				break
			}
		}
		if !matched { continue }
		excluded := false
		for g in fl.exclude {
			if glob_matches(g, cfg_rel, false, DEFAULT_IGNORE_CASE) || (g.dir_only && glob_matches_dir_ancestor(g, cfg_rel, DEFAULT_IGNORE_CASE)) {
				excluded = true
				break
			}
		}
		if !excluded {
			return fi, true
		}
	}
	return -1, false
}

@(private, optimization_mode = "favor_size")
walk_match_named_filter :: proc(cfg: ^Project_Config, path: string, alloc: runtime.Allocator) -> (idx: int, ok: bool) {
	if cfg == nil || !cfg.loaded || len(cfg.filters) == 0 { return -1, false }
	// If path is already a recognized data format or bound by a rule's format, treat it as data.
	if _, _, is_data := detect_path_format(path); is_data { return -1, false }
	if _, _, is_rule_fmt := config_rule_format_for_path(cfg, path, alloc); is_rule_fmt { return -1, false }
	rel, outside, rok := config_path_rel(cfg, path, alloc)
	if !rok { return -1, false }
	defer delete(rel, alloc)
	if outside && !cfg.explicit { return -1, false }
	return walk_match_filter_rel(cfg, rel)
}

@(private, optimization_mode = "favor_size")
walk_reads :: proc(w: ^Walker, rel, name, cfg_rel: string) -> bool {
	dir_matched := false
	#reverse for g in w.globs {
		if glob_matches(g, rel, false, DEFAULT_IGNORE_CASE) {
			return !g.negated
		}
		if g.dir_only && !g.negated && glob_matches_dir_ancestor(g, rel, DEFAULT_IGNORE_CASE) {
			dir_matched = true
			break
		}
	}
	if w.includes && !dir_matched {
		return false
	}
	if !w.includes && w.in_cfg_root && w.cfg != nil && len(w.cfg.files.include) > 0 {
		if !cfg_file_included(w.cfg.files.include, cfg_rel) {
			return false
		}
	}
	_, comp := engine.strip_compression_suffix(name)
	if comp != .None {
		if w.in_place {
			if w.compress != .Auto || (comp != .Gzip && comp != .Zstd && comp != .Lz4) {
				return false
			}
		} else if comp != .Gzip && comp != .Zstd && comp != .Zlib && comp != .Lz4 && comp != .Bzip2 && comp != .Xz {
			return false
		}
	}
	sp: engine.Spec
	fr: engine.Framing
	ok := false
	if w.in_cfg_root && w.cfg != nil {
		sp, fr, ok = config_rule_format_for_rel(w.cfg, cfg_rel)
	}
	if !ok {
		sp, fr, ok = detect_path_format(name)
	}
	if !ok {
		return false
	}
	if !w.has_from {
		if w.seq {
			fe, fok := engine.entry_of_spec(sp)
			return fok && fe.id == .Json && (fr == .Single || fr == .Seq)
		}
		return true
	}
	return walk_matches_from(sp, fr, w.from_spec, w.from_framing, w.seq)
}

@(private = "file", optimization_mode = "favor_size")
walk_matches_from :: proc(file_sp: engine.Spec, file_fr: engine.Framing, want_sp: engine.Spec, want_fr: engine.Framing, seq := false) -> bool {
	fe, fok := engine.entry_of_spec(file_sp)
	we, wok := engine.entry_of_spec(want_sp)
	if !fok || !wok {
		return false
	}
	if fe.family != we.family {
		return false
	}
	if fe.family == .Json {
		if fe.id == we.id && file_fr == want_fr {
			return true
		}
		if (we.id == .Jsonc || we.id == .Json5) && fe.id == .Json && file_fr == .Single {
			return true
		}
		if seq && we.id == .Json && want_fr == .Single && fe.id == .Json && file_fr == .Seq {
			return true
		}
		return false
	}
	if fe.family == .Dsv {
		return fe.id == we.id
	}
	return true
}

@(private, optimization_mode = "favor_size")
last_negated :: proc(globs: []Glob, rel: string, dir: bool, ignore_case: bool) -> bool {
	#reverse for g in globs {
		if glob_matches(g, rel, dir, ignore_case) {
			return g.negated
		}
	}
	return false
}
