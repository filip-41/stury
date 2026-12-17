package cli

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:strings"

@(private, rodata)
IGNORE_FILE_NAMES := [3]string{".gitignore", ".ignore", ".sturyignore"}

@(private, optimization_mode = "favor_size")
read_dir_ignores :: proc(w: ^Walker, dir, sep, base: string, mask := [3]bool{true, true, true}) {
	for name, i in IGNORE_FILE_NAMES {
		if !mask[i] { continue }
		ig := strings.concatenate({dir, sep, name}, w.alloc)
		read_ignores(w, ig, base)
		delete(ig, w.alloc)
	}
}

// Locates the git work tree containing `root` (a directory holding `.git` at or above `root`)
// and loads global excludes, repository `info/exclude`, and `.gitignore` files from the work
// tree root down to `root`'s parent. Returns true if `root` itself or an ancestor is ignored.
@(private, optimization_mode = "favor_size")
open_work_tree :: proc(w: ^Walker, root: string) -> (skipped: bool) {
	abs, aerr := ci_resolve_abs_clean(root, w.alloc)
	if aerr != nil || abs == "" {
		return false
	}
	defer delete(abs, w.alloc)
	trimmed := ci_trim_trailing_slash(abs)

	top := trimmed
	found := false
	for {
		if probe_dir_entry(top, ".git", w.alloc) {
			found = true
			break
		}
		parent := os.dir(top)
		if parent == "" || parent == top {
			break
		}
		top = parent
	}
	if !found {
		return false
	}

	rel_raw := strings.trim_left(trimmed[len(top):], "/")
	w.above = strings.clone(rel_raw, w.alloc) if rel_raw != "" else ""
	w.in_work_tree = true

	top_sep := path_join_sep(top)
	git_path := strings.concatenate({top, top_sep, ".git"}, w.alloc)
	git_dir := git_path
	// A linked work tree or submodule stores a `.git` file pointing at its git directory.
	if text, ferr := os.read_entire_file(git_path, w.alloc); ferr == nil {
		defer delete(text, w.alloc)
		line := strings.trim_space(string(text))
		if strings.has_prefix(line, "gitdir:") {
			named := strings.trim_space(line[len("gitdir:"):])
			resolved := strings.clone(named, w.alloc) if filepath.is_abs(named) else strings.concatenate({top, top_sep, named}, w.alloc)
			delete(git_dir, w.alloc)
			git_dir = resolved
			common_path := strings.concatenate({git_dir, "/commondir"}, w.alloc)
			if common, cerr := os.read_entire_file(common_path, w.alloc); cerr == nil {
				defer delete(common, w.alloc)
				cval := strings.trim_space(string(common))
				cdir := strings.clone(cval, w.alloc) if filepath.is_abs(cval) else strings.concatenate({git_dir, "/", cval}, w.alloc)
				delete(git_dir, w.alloc)
				git_dir = cdir
			}
			delete(common_path, w.alloc)
		}
	}
	defer delete(git_dir, w.alloc)

	cfg_path := strings.concatenate({git_dir, "/config"}, w.alloc)
	if ic, has_ic := read_git_core_ignorecase(cfg_path, w.alloc); has_ic {
		w.ignore_case = ic
	}
	delete(cfg_path, w.alloc)

	if gex := global_excludes(w.alloc); gex != "" {
		read_ignores(w, gex, "")
		delete(gex, w.alloc)
	}
	excl_path := strings.concatenate({git_dir, "/info/exclude"}, w.alloc)
	read_ignores(w, excl_path, "")
	delete(excl_path, w.alloc)

	if w.above != "" {
		read_dir_ignores(w, top, top_sep, "")
	}
	for i := 0; i < len(w.above); i += 1 {
		if w.above[i] == '/' {
			prefix := w.above[:i]
			if ignored(w, prefix, true) { return true }
			anc_dir := strings.concatenate({top, top_sep, prefix}, w.alloc)
			read_dir_ignores(w, anc_dir, "/", prefix)
			delete(anc_dir, w.alloc)
		}
	}
	return w.above != "" && ignored(w, w.above, true)
}

@(private = "file", optimization_mode = "favor_size")
read_git_core_value :: proc(config_path, want_key: string, alloc: runtime.Allocator) -> (val: string, found: bool) {
	text, err := os.read_entire_file(config_path, alloc)
	if err != nil {
		return "", false
	}
	defer delete(text, alloc)
	s, section := string(text), ""
	last := ""
	for raw in strings.split_lines_iterator(&s) {
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' || line[0] == ';' {
			continue
		}
		if strings.has_prefix(line, "[") {
			section = line
			continue
		}
		if !strings.equal_fold(section, "[core]") {
			continue
		}
		key, eq, v := strings.partition(line, "=")
		if eq != "" && strings.equal_fold(strings.trim_space(key), want_key) {
			in_q := false
			cut := len(v)
			for idx := 0; idx < len(v); idx += 1 {
				ch := v[idx]
				if ch == '\\' && in_q && idx + 1 < len(v) {
					idx += 1
					continue
				}
				if ch == '"' {
					in_q = !in_q
				} else if !in_q && (ch == '#' || ch == ';') {
					cut = idx
					break
				}
			}
			last = strings.trim_space(v[:cut])
			found = true
		}
	}
	if !found {
		return "", false
	}
	return strings.clone(last, alloc), true
}

@(private = "file", optimization_mode = "favor_size")
read_git_core_ignorecase :: proc(config_path: string, alloc: runtime.Allocator) -> (val: bool, found: bool) {
	tv, ok := read_git_core_value(config_path, "ignorecase", alloc)
	if !ok {
		return false, false
	}
	defer delete(tv, alloc)
	if strings.equal_fold(tv, "true") || tv == "1" || strings.equal_fold(tv, "yes") || strings.equal_fold(tv, "on") {
		return true, true
	}
	if strings.equal_fold(tv, "false") || tv == "0" || strings.equal_fold(tv, "no") || strings.equal_fold(tv, "off") {
		return false, true
	}
	return false, false
}

@(private = "file", optimization_mode = "favor_size")
read_git_excludesfile :: proc(config_path, home: string, alloc: runtime.Allocator) -> (string, bool) {
	raw, ok := read_git_core_value(config_path, "excludesfile", alloc)
	if !ok {
		return "", false
	}
	defer delete(raw, alloc)
	path := strings.trim(raw, "\"")
	if strings.has_prefix(path, "~/") && home != "" {
		return strings.concatenate({home, path[1:]}, alloc), true
	}
	return strings.clone(path, alloc), true
}

// User's global git excludes file: `core.excludesFile` from `$GIT_CONFIG_GLOBAL` or `~/.gitconfig`,
// else `$XDG_CONFIG_HOME/git/ignore`, else `~/.config/git/ignore`.
@(private = "file", optimization_mode = "favor_size")
global_excludes :: proc(alloc: runtime.Allocator) -> string {
	home, has_home := os.lookup_env("HOME", alloc)
	if !has_home {
		when ODIN_OS == .Windows {
			home, has_home = os.lookup_env("USERPROFILE", alloc)
		}
	}
	defer if has_home { delete(home, alloc) }

	if gcfg, has_gcfg := os.lookup_env("GIT_CONFIG_GLOBAL", alloc); has_gcfg {
		defer delete(gcfg, alloc)
		if gcfg != "" {
			if p, ok := read_git_excludesfile(gcfg, home, alloc); ok {
				return p
			}
		}
	} else if has_home && home != "" {
		cfg := strings.concatenate({home, "/.gitconfig"}, alloc)
		p, ok := read_git_excludesfile(cfg, home, alloc)
		delete(cfg, alloc)
		if ok {
			return p
		}
	}

	if xdg, has_xdg := os.lookup_env("XDG_CONFIG_HOME", alloc); has_xdg {
		defer delete(xdg, alloc)
		if xdg != "" {
			return strings.concatenate({xdg, "/git/ignore"}, alloc)
		}
	}
	if has_home && home != "" {
		return strings.concatenate({home, "/.config/git/ignore"}, alloc)
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
trim_unescaped_trailing_spaces :: proc "contextless" (line: string) -> string {
	end := len(line)
	for end > 0 && line[end - 1] == ' ' {
		bs := 0
		for k := end - 2; k >= 0 && line[k] == '\\'; k -= 1 {
			bs += 1
		}
		if bs % 2 == 1 {
			break
		}
		end -= 1
	}
	return line[:end]
}

// Loads ignore rules from `path` scoped to `base` (relative to git work tree root).
@(private = "file", optimization_mode = "favor_size")
read_ignores :: proc(w: ^Walker, path, base: string) {
	text, err := os.read_entire_file(path, w.alloc)
	if err != nil {
		return
	}
	base_owned := strings.clone(base, w.alloc) if base != "" else ""
	append(&w.ignore_files, Ignore_File{text = text, base = base_owned})

	s := strings.trim_prefix(string(text), "\xEF\xBB\xBF")
	for raw in strings.split_lines_iterator(&s) {
		line := trim_unescaped_trailing_spaces(raw)
		if line == "" || line[0] == '#' {
			continue
		}
		g := glob_of(line)
		if g.pattern != "" {
			append(&w.ignores, Ignore_Rule{glob = g, base = base_owned})
		}
	}
}

@(private, optimization_mode = "favor_size")
ignored :: proc(w: ^Walker, path: string, dir: bool) -> bool {
	if len(w.ignores) == 0 {
		return false
	}
	#reverse for r in w.ignores {
		p := path
		if r.base != "" {
			if len(path) <= len(r.base) || path[len(r.base)] != '/' || !strings.has_prefix(path, r.base) {
				continue
			}
			p = path[len(r.base) + 1:]
		}
		if glob_matches(r.glob, p, dir, w.ignore_case) {
			return !r.glob.negated
		}
	}
	return false
}
