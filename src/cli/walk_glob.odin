package cli

import "base:runtime"
import "core:strings"
import "stury:engine"
import "stury:lib/base/spell"

glob_of :: spell.glob_of

@(optimization_mode = "favor_size")
glob_matches :: proc(g: Glob, rel: string, dir: bool, ignore_case := DEFAULT_IGNORE_CASE) -> bool {
	return spell.glob_matches(g, rel, dir, ignore_case)
}

@(optimization_mode = "favor_size")
glob_match :: proc(p, s: string, ignore_case := DEFAULT_IGNORE_CASE) -> bool {
	return spell.glob_match(p, s, ignore_case)
}

class_end :: spell.glob_class_end

@(private, optimization_mode = "favor_size")
glob_matches_dir_ancestor :: proc(g: Glob, rel: string) -> bool {
	for i := 0; i < len(rel); i += 1 {
		if rel[i] == '/' && glob_matches(g, rel[:i], true, DEFAULT_IGNORE_CASE) {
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
cfg_glob_list_matches :: proc(globs: []Glob, cfg_rel: string, fallback: bool, outside_explicit := false) -> bool {
	#reverse for g in globs {
		if cfg_glob_matches_path(g, cfg_rel, outside_explicit) { return !g.negated }
	}
	return fallback
}

@(private, optimization_mode = "favor_size")
has_positive_glob :: proc(globs: []Glob) -> bool {
	for g in globs {
		if !g.negated { return true }
	}
	return false
}

@(private)
Cli_Glob_Hit :: enum u8 { None, Include, Exclude, Dir_Match }

@(private, optimization_mode = "favor_size")
cli_glob_match_file :: proc(globs: []Glob, rel: string) -> Cli_Glob_Hit {
	#reverse for g in globs {
		if glob_matches(g, rel, false, DEFAULT_IGNORE_CASE) {
			return .Exclude if g.negated else .Include
		}
		if g.dir_only && !g.negated && glob_matches_dir_ancestor(g, rel) {
			return .Dir_Match
		}
	}
	return .None
}

@(private, optimization_mode = "favor_size")
walk_cli_globs_allow :: proc(globs: []Glob, rel: string, has_pos := true) -> bool {
	switch cli_glob_match_file(globs, rel) {
	case .Include, .Dir_Match: return true
	case .Exclude:             return false
	case .None:                return !has_pos
	}
	return false
}

@(private, optimization_mode = "favor_size")
walk_match_filter_rel :: proc(cfg: ^Project_Config, cfg_rel: string, outside := false) -> (idx: int, ok: bool) {
	if cfg == nil || !cfg.loaded || cfg_rel == "" { return -1, false }
	#reverse for &fl, fi in cfg.filters {
		if rule_matches_rel(fl.files, fl.exclude, cfg_rel, outside) {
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
	rel, outside, rok := config_path_rel(cfg, path, alloc)
	if !rok { return -1, false }
	defer delete(rel, alloc)
	if outside && !cfg.explicit { return -1, false }
	if _, _, is_rule_fmt := config_rule_format_for_rel(cfg, rel, outside); is_rule_fmt { return -1, false }
	return walk_match_filter_rel(cfg, rel, outside)
}

@(private, optimization_mode = "favor_size")
walk_file_format :: proc(w: ^Walker, name, cfg_rel: string) -> (sp: engine.Spec, fr: engine.Framing, ok: bool) {
	if w.in_cfg_root {
		sp, fr, ok = config_rule_format_for_rel(w.cfg, cfg_rel)
	}
	if !ok {
		sp, fr, ok = detect_path_format(name)
	}
	return
}

@(private, optimization_mode = "favor_size")
walk_reads :: proc(w: ^Walker, glob_hit: Cli_Glob_Hit, name, cfg_rel: string) -> bool {
	if !walk_reads_pre(w, glob_hit, name, cfg_rel) { return false }
	if w.accept_any_ext || glob_hit == .Include { return true }
	sp, fr, ok := walk_file_format(w, name, cfg_rel)
	return walk_reads_fmt_ok(w, sp, fr, ok)
}

@(private, optimization_mode = "favor_size")
walk_reads_with_fmt :: proc(w: ^Walker, glob_hit: Cli_Glob_Hit, name, cfg_rel: string, sp: engine.Spec, fr: engine.Framing, fmt_ok: bool) -> bool {
	if !walk_reads_pre(w, glob_hit, name, cfg_rel) { return false }
	if w.accept_any_ext || glob_hit == .Include { return true }
	return walk_reads_fmt_ok(w, sp, fr, fmt_ok)
}

@(private = "file", optimization_mode = "favor_size")
walk_reads_pre :: proc(w: ^Walker, glob_hit: Cli_Glob_Hit, name, cfg_rel: string) -> bool {
	switch glob_hit {
	case .Include:   return true
	case .Exclude:   return false
	case .None:      if w.includes { return false }
	case .Dir_Match:
	}
	if !w.includes && w.in_cfg_root && len(w.cfg.files.include) > 0 {
		if !cfg_glob_list_matches(w.cfg.files.include, cfg_rel, !w.cfg_inc_pos) {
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
	return true
}

@(private = "file", optimization_mode = "favor_size")
walk_reads_fmt_ok :: proc(w: ^Walker, sp: engine.Spec, fr: engine.Framing, ok: bool) -> bool {
	if !ok { return false }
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
last_negated :: proc(globs: []Glob, rel: string) -> bool {
	#reverse for g in globs {
		if glob_matches(g, rel, true, DEFAULT_IGNORE_CASE) {
			return g.negated
		}
	}
	return false
}
