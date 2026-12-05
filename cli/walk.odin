package cli

// Deterministic directory walking, gitignore-syntax `-g`/`--glob` filtering, `.gitignore`
// honouring inside git work trees, and `--files-from` list expansion.
//
// All state lives in explicit structs (`Walker`, `Walk_Result`) backed by an explicit
// `runtime.Allocator` — no package-global mutable state and no leaks.

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "stury:engine"

DEFAULT_IGNORE_CASE :: ODIN_OS == .Darwin || ODIN_OS == .Windows
MAX_WALK_DEPTH :: 256

Walk_Entry_Kind :: enum u8 {
	Unknown,
	File,
	Dir,
	Other,
}

Walk_Dir_Entry :: struct {
	name: string,
	kind: Walk_Entry_Kind,
}

// A glob in gitignore(5) syntax: `*` and `?` within a segment, `[...]` a character class,
// `**` across directories. Leading `!` negates, trailing `/` matches directories only, and a
// leading or internal `/` anchors the pattern to the walk root (or ignore file's directory).
Glob :: struct {
	pattern:  string,
	negated:  bool,
	dir_only: bool,
	anchored: bool,
}

Walk_Filter_Hit :: struct {
	path:       string,
	filter_idx: int,
}

Walk_Result :: struct {
	files:        [dynamic]string,
	filter_files: [dynamic]Walk_Filter_Hit,
	unlisted:     map[string]os.Error,
	walked:       bool, // true when any directory was walked or `--files-from` was used
	walked_dir:   bool, // true when any directory argument was walked (controls `--each` hint)
	alloc:        runtime.Allocator,
}

@(private = "file", rodata)
VCS_DIRS := [4]string{".git", ".hg", ".svn", ".jj"}

@(private = "file")
Ignore_Rule :: struct {
	glob: Glob,
	base: string, // borrows from `Ignore_File.base`
}

@(private = "file")
Ignore_File :: struct {
	text: []u8,
	base: string,
}

@(private = "file")
Walker :: struct {
	globs:         []Glob,
	includes:      bool,
	has_from:      bool,
	from_spec:     engine.Spec,
	from_framing:  engine.Framing,
	seq:           bool,
	in_place:      bool,
	use_ignore:    bool,
	ignore_case:   bool,
	in_work_tree:  bool,
	above:         string, // walk root relative to git work tree root (owned when non-empty)
	cfg:           ^Project_Config,
	use_cfg_excl:  bool,
	collect_fltrs: bool,
	in_cfg_root:   bool,
	cfg_above:     string, // walk root relative to cfg.root_dir (owned when non-empty)
	ignores:       [dynamic]Ignore_Rule,
	ignore_files:  [dynamic]Ignore_File,
	out:           ^Walk_Result,
	alloc:         runtime.Allocator,
}

walk_result_destroy :: proc(wr: ^Walk_Result) {
	if wr == nil || wr.alloc.procedure == nil {
		return
	}
	for p in wr.files {
		delete(p, wr.alloc)
	}
	for fh in wr.filter_files {
		delete(fh.path, wr.alloc)
	}
	delete(wr.files)
	delete(wr.filter_files)
	delete(wr.unlisted)
	wr^ = {}
}

can_walk_command :: proc "contextless" (cmd: Command, sv: Schema_Verb) -> bool {
	#partial switch cmd {
	case .Run, .Check, .Fmt, .Edit:
		return true
	case .Schema:
		return sv == .Infer || sv == .Check
	}
	return false
}

walk_is_unlisted :: proc(o: ^Options, path: string) -> bool {
	if o == nil || o.unlisted == nil {
		return false
	}
	return path in o.unlisted^
}

walk_report_unlisted :: proc(o: ^Options, path: string, stderr_w: io.Writer) -> bool {
	if o == nil || o.unlisted == nil {
		return false
	}
	if err, ok := o.unlisted^[path]; ok {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not open directory %s: %s\n", path, format_os_error(err))
		}
		return true
	}
	return false
}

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

glob_match :: proc(p, s: string, ignore_case := DEFAULT_IGNORE_CASE) -> bool {
	return glob_match_impl(p, s, ignore_case, true)
}

@(private = "file")
fold_ascii :: #force_inline proc "contextless" (c: byte) -> byte {
	return c + 32 if ('A' <= c && c <= 'Z') else c
}

@(private = "file")
glob_match_impl :: proc(p, s: string, ignore_case: bool, at_seg_start: bool) -> bool {
	p, s := p, s
	seg := at_seg_start
	for len(p) > 0 {
		switch {
		case seg && strings.has_prefix(p, "**/"):
			// Zero or more directory segments.
			for rest := s; !glob_match_impl(p[3:], rest, ignore_case, true); {
				slash := strings.index_byte(rest, '/')
				if slash < 0 {
					return false
				}
				rest = rest[slash + 1:]
			}
			return true
		case seg && p == "**":
			return true
		case p[0] == '*':
			for len(p) > 1 && p[1] == '*' {
				p = p[1:]
			}
			for i in 0 ..= len(s) {
				if glob_match_impl(p[1:], s[i:], ignore_case, false) {
					return true
				}
				if i < len(s) && s[i] == '/' {
					break
				}
			}
			return false
		case len(s) == 0:
			return false
		case p[0] == '?':
			if s[0] == '/' {
				return false
			}
			p = p[1:]
			seg = false
		case p[0] == '[' && class_end(p) > 0:
			if s[0] == '/' || !class_match(p, s[0], ignore_case) {
				return false
			}
			p = p[class_end(p):]
			seg = false
		case:
			if p[0] == '\\' && len(p) > 1 {
				p = p[1:]
			}
			pc, sc := p[0], s[0]
			if ignore_case {
				if fold_ascii(pc) != fold_ascii(sc) {
					return false
				}
			} else if pc != sc {
				return false
			}
			seg = pc == '/'
			p = p[1:]
		}
		s = s[1:]
	}
	return len(s) == 0
}

// Length of a `[...]` class at the start of `p`, or 0 when unclosed.
// `!` or `^` after `[` negates the class; a literal `]` right after `[` or `[!` is a member.
@(private = "file")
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

@(private = "file")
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

// Resolves `o.files` and `--files-from` into `wr`, expanding directories recursively in deterministic
// byte order. Returns false (having reported the error to `stderr_w`) on usage or list-open errors.
resolve_input_files :: proc(
	o: ^Options,
	wr: ^Walk_Result,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> bool {
	named := make([dynamic]string, 0, len(o.files), alloc)
	defer delete(named)
	for p in o.files {
		append(&named, p)
	}

	list_owned: []u8
	defer delete(list_owned, alloc)
	has_list := o.files_from != ""
	if has_list {
		list_bytes: []u8
		if o.files_from == "-" {
			if sb, has_mem := stdin_override.?; has_mem {
				list_bytes = sb
			} else {
				raw, rok := read_open_file_heap(os.stdin, "-", 0, stderr_w, alloc)
				if !rok {
					return false
				}
				list_owned = raw
				list_bytes = raw
			}
		} else {
			raw, rerr := os.read_entire_file(o.files_from, alloc)
			if rerr != nil {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: Could not open file %s: %s\n", o.files_from, format_os_error(rerr))
				}
				return false
			}
			list_owned = raw
			list_bytes = raw
		}

		s := string(list_bytes)
		nul := bytes.index_byte(list_bytes, 0) >= 0
		delim := "\x00" if nul else "\n"
		for line in strings.split_iterator(&s, delim) {
			name := line if nul else strings.trim_suffix(line, "\r")
			if name != "" {
				append(&named, name)
			}
		}

		if o.files_from == "-" {
			for p in named {
				if p == "-" {
					if stderr_w.procedure != nil {
						fmt.wprintln(stderr_w, "stury: --files-from - reads the list of files from standard input, which then holds no input")
					}
					return false
				}
			}
		}
		if o.in_place {
			for p in named {
				if p == "-" {
					if stderr_w.procedure != nil {
						fmt.wprintln(stderr_w, "stury: --in-place cannot rewrite stdin (-)")
					}
					return false
				}
			}
		}
	}

	is_check := o.command == .Check || (o.command == .Schema && o.schema_verb == .Check)
	use_cfg_excl := .No_Ignore not_in o.cli_set
	wr^ = walk_paths(named[:], o.globs[:], o.has_from, o.from_spec, o.from_framing, !o.no_ignore, alloc, o.seq, o.in_place, o.project_config, use_cfg_excl, is_check)
	if has_list {
		wr.walked = true
	}
	return true
}

// Walks `named` paths, expanding directories recursively according to `globs`, `--from`, and
// git ignore rules (when `use_ignore`). Every string in the returned `Walk_Result` is owned by it
// and freed by `walk_result_destroy`.
walk_paths :: proc(
	named: []string,
	globs: []Glob,
	has_from: bool,
	from_spec: engine.Spec,
	from_framing: engine.Framing,
	use_ignore: bool,
	alloc: runtime.Allocator,
	seq := false,
	in_place := false,
	cfg: ^Project_Config = nil,
	use_cfg_excl := true,
	collect_filters := false,
) -> (wr: Walk_Result) {
	wr = {
		files        = make([dynamic]string, 0, len(named), alloc),
		filter_files = make([dynamic]Walk_Filter_Hit, 0, 0, alloc),
		unlisted     = make(map[string]os.Error, 0, alloc),
		alloc        = alloc,
	}
	has_cfg := cfg != nil && cfg.loaded
	w := Walker{
		globs         = globs,
		includes      = has_positive_glob(globs),
		has_from      = has_from,
		from_spec     = from_spec,
		from_framing  = from_framing,
		seq           = seq,
		in_place      = in_place,
		use_ignore    = use_ignore,
		ignore_case   = DEFAULT_IGNORE_CASE,
		cfg           = cfg if has_cfg else nil,
		use_cfg_excl  = use_cfg_excl,
		collect_fltrs = collect_filters && has_cfg && len(cfg.filters) > 0,
		ignores       = make([dynamic]Ignore_Rule, alloc),
		ignore_files  = make([dynamic]Ignore_File, alloc),
		out           = &wr,
		alloc         = alloc,
	}
	defer {
		pop_ignores(&w, 0, 0)
		delete(w.ignores)
		delete(w.ignore_files)
		if w.above != "" {
			delete(w.above, alloc)
		}
		if w.cfg_above != "" {
			delete(w.cfg_above, alloc)
		}
	}

	for path in named {
		if path != "-" && is_named_dir(path, alloc) {
			wr.walked = true
			wr.walked_dir = true
			w.ignore_case = DEFAULT_IGNORE_CASE
			w.in_work_tree = false
			if w.above != "" {
				delete(w.above, alloc)
				w.above = ""
			}
			w.in_cfg_root = false
			if w.cfg_above != "" {
				delete(w.cfg_above, alloc)
				w.cfg_above = ""
			}
			if w.cfg != nil {
				if crel, outside, rok := config_path_rel(w.cfg, path, alloc); rok {
					if !outside {
						w.in_cfg_root = true
						if crel != "." {
							w.cfg_above = crel
						} else {
							delete(crel, alloc)
						}
					} else {
						delete(crel, alloc)
					}
				}
			}
			skipped := open_work_tree(&w, path) if w.use_ignore else false
			if !skipped {
				walk_dir(&w, path, "", 0)
			}
			pop_ignores(&w, 0, 0)
			if w.above != "" {
				delete(w.above, alloc)
				w.above = ""
			}
			if w.cfg_above != "" {
				delete(w.cfg_above, alloc)
				w.cfg_above = ""
			}
			w.in_work_tree = false
			w.in_cfg_root = false
		} else {
			if w.collect_fltrs && path != "-" {
				if fidx, matched := walk_match_named_filter(w.cfg, path, alloc); matched {
					append(&wr.filter_files, Walk_Filter_Hit{path = strings.clone(path, alloc), filter_idx = fidx})
					continue
				}
			}
			append(&wr.files, strings.clone(path, alloc))
		}
	}
	return wr
}

@(private = "file")
has_positive_glob :: proc(globs: []Glob) -> bool {
	for g in globs {
		if !g.negated {
			return true
		}
	}
	return false
}

// Uses `stat` (following symlinks) so a symlink to a directory named on the command line is walked.
@(private = "file")
is_named_dir :: proc(path: string, alloc: runtime.Allocator) -> bool {
	fi, err := os.stat(path, alloc)
	if err != nil {
		return false
	}
	is_d := fi.type == .Directory
	os.file_info_delete(fi, alloc)
	return is_d
}

@(private = "file")
pop_ignores :: proc(w: ^Walker, rules_mark, files_mark: int) {
	resize(&w.ignores, rules_mark)
	for i in files_mark ..< len(w.ignore_files) {
		delete(w.ignore_files[i].text, w.alloc)
		if w.ignore_files[i].base != "" {
			delete(w.ignore_files[i].base, w.alloc)
		}
	}
	resize(&w.ignore_files, files_mark)
}

@(private = "file")
path_join_sep :: proc(dir: string) -> string {
	if len(dir) > 0 && os.is_path_separator(dir[len(dir) - 1]) {
		return ""
	}
	when ODIN_OS == .Windows {
		has_fwd, has_back := false, false
		for b in transmute([]u8)dir {
			if b == '/' { has_fwd = true } else if b == '\\' { has_back = true }
		}
		if has_fwd && !has_back {
			return "/"
		}
		return "\\"
	}
	return "/"
}

@(private = "file")
walk_dir :: proc(w: ^Walker, dir, rel: string, depth: int) {
	if depth > MAX_WALK_DEPTH {
		return
	}
	entries, err := walk_list_dir(dir, w.alloc)
	if err != nil {
		kept := strings.clone(dir, w.alloc)
		if kept not_in w.out.unlisted {
			w.out.unlisted[kept] = err
		}
		append(&w.out.files, kept)
		return
	}
	defer {
		for e in entries {
			delete(e.name, w.alloc)
		}
		delete(entries)
	}

	sep := path_join_sep(dir)

	// Resolve DT_UNKNOWN entries via lstat (no symlink following) before sorting so directory
	// entries always sort with their trailing `/` byte.
	for &e in entries {
		if e.kind == .Unknown {
			full := strings.concatenate({dir, sep, e.name}, w.alloc)
			info, lerr := os.lstat(full, w.alloc)
			delete(full, w.alloc)
			if lerr != nil {
				e.kind = .Other
			} else {
				#partial switch info.type {
				case .Regular:   e.kind = .File
				case .Directory: e.kind = .Dir
				case:            e.kind = .Other
				}
				os.file_info_delete(info, w.alloc)
			}
		}
	}

	slice.sort_by(entries[:], walk_before)

	rules_mark := len(w.ignores)
	files_mark := len(w.ignore_files)
	defer pop_ignores(w, rules_mark, files_mark)

	if w.in_work_tree {
		for e in entries {
			if e.name == ".gitignore" && e.kind == .File {
				gi_path := strings.concatenate({dir, sep, e.name}, w.alloc)
				base_rel, base_owned := under_work_tree(w, rel)
				read_ignores(w, gi_path, base_rel)
				delete(gi_path, w.alloc)
				if base_owned {
					delete(base_rel, w.alloc)
				}
			}
		}
	}

	for e in entries {
		if e.kind != .Dir && e.kind != .File {
			continue
		}
		sub, sub_owned := join_rel(rel, e.name, w.alloc)
		defer if sub_owned { delete(sub, w.alloc) }

		if e.kind == .Dir {
			if is_vcs_dir(e.name) {
				continue
			}
			if w.in_work_tree {
				wt_path, wt_owned := under_work_tree(w, sub)
				is_ign := ignored(w, wt_path, true)
				if wt_owned {
					delete(wt_path, w.alloc)
				}
				if is_ign {
					continue
				}
			}
			if last_negated(w.globs, sub, true, DEFAULT_IGNORE_CASE) {
				continue
			}
			if w.in_cfg_root && w.use_cfg_excl && w.cfg != nil && len(w.cfg.files.exclude) > 0 {
				cfg_sub, cfg_owned := join_rel(w.cfg_above, sub, w.alloc)
				is_ex := cfg_dir_excluded(w.cfg.files.exclude, cfg_sub)
				if cfg_owned { delete(cfg_sub, w.alloc) }
				if is_ex {
					continue
				}
			}
			if depth >= MAX_WALK_DEPTH {
				continue
			}
			child_dir := strings.concatenate({dir, sep, e.name}, w.alloc)
			walk_dir(w, child_dir, sub, depth + 1)
			delete(child_dir, w.alloc)
		} else {
			if w.in_work_tree {
				wt_path, wt_owned := under_work_tree(w, sub)
				is_ign := ignored(w, wt_path, false)
				if wt_owned {
					delete(wt_path, w.alloc)
				}
				if is_ign {
					continue
				}
			}
			cfg_sub := ""
			cfg_owned := false
			if w.in_cfg_root {
				cfg_sub, cfg_owned = join_rel(w.cfg_above, sub, w.alloc)
			}
			defer if cfg_owned { delete(cfg_sub, w.alloc) }
			if w.in_cfg_root && w.use_cfg_excl && w.cfg != nil && len(w.cfg.files.exclude) > 0 {
				if cfg_file_excluded(w.cfg.files.exclude, cfg_sub) {
					continue
				}
			}
			if w.collect_fltrs && w.in_cfg_root && w.cfg != nil {
				_, _, is_rule_fmt := config_rule_format_for_rel(w.cfg, cfg_sub)
				_, _, is_data_fmt := detect_path_format(e.name)
				if !is_rule_fmt && !is_data_fmt && !last_negated(w.globs, sub, false, DEFAULT_IGNORE_CASE) && (!w.includes || walk_cli_globs_allow(w.globs, sub)) {
					if fidx, matched := walk_match_filter_rel(w.cfg, cfg_sub); matched {
						append(&w.out.filter_files, Walk_Filter_Hit{
							path       = strings.concatenate({dir, sep, e.name}, w.alloc),
							filter_idx = fidx,
						})
						continue
					}
				}
			}
			if !walk_reads(w, sub, e.name, cfg_sub) {
				continue
			}
			append(&w.out.files, strings.concatenate({dir, sep, e.name}, w.alloc))
		}
	}
}

@(private = "file")
is_vcs_dir :: proc "contextless" (name: string) -> bool {
	for v in VCS_DIRS {
		if name == v {
			return true
		}
	}
	return false
}

@(private = "file")
join_rel :: proc(rel, name: string, alloc: runtime.Allocator) -> (string, bool) {
	if rel == "" {
		return name, false
	}
	return strings.concatenate({rel, "/", name}, alloc), true
}

// Byte-order comparator where directories compare as `name + "/"`, placing a directory's subtree
// at its exact full-path byte order among siblings.
@(private = "file")
walk_before :: proc(a, b: Walk_Dir_Entry) -> bool {
	n := min(len(a.name), len(b.name))
	if a.name[:n] != b.name[:n] {
		return a.name[:n] < b.name[:n]
	}
	after :: proc(e: Walk_Dir_Entry, idx: int) -> int {
		return int(e.name[idx]) if idx < len(e.name) else '/' if e.kind == .Dir else -1
	}
	return after(a, n) < after(b, n)
}

@(private)
glob_matches_dir_ancestor :: proc(g: Glob, rel: string, ignore_case: bool) -> bool {
	for i := 0; i < len(rel); i += 1 {
		if rel[i] == '/' && glob_matches(g, rel[:i], true, ignore_case) {
			return true
		}
	}
	return false
}

@(private = "file")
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

@(private = "file")
cfg_file_excluded :: proc(excludes: []Glob, cfg_rel: string) -> bool {
	#reverse for g in excludes {
		if glob_matches(g, cfg_rel, false, DEFAULT_IGNORE_CASE) || (g.dir_only && glob_matches_dir_ancestor(g, cfg_rel, DEFAULT_IGNORE_CASE)) {
			return !g.negated
		}
	}
	return false
}

@(private = "file")
cfg_file_included :: proc(includes: []Glob, cfg_rel: string) -> bool {
	for g in includes {
		if g.negated { continue }
		if glob_matches(g, cfg_rel, false, DEFAULT_IGNORE_CASE) || (g.dir_only && glob_matches_dir_ancestor(g, cfg_rel, DEFAULT_IGNORE_CASE)) {
			return true
		}
	}
	return false
}

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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
	if comp != .None && (w.in_place || (comp != .Gzip && comp != .Zstd)) {
		return false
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

@(private = "file")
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

@(private = "file")
last_negated :: proc(globs: []Glob, rel: string, dir: bool, ignore_case: bool) -> bool {
	#reverse for g in globs {
		if glob_matches(g, rel, dir, ignore_case) {
			return g.negated
		}
	}
	return false
}

// Locates the git work tree containing `root` (a directory holding `.git` at or above `root`)
// and loads global excludes, repository `info/exclude`, and `.gitignore` files from the work
// tree root down to `root`'s parent. Returns true if `root` itself or an ancestor is ignored.
@(private = "file")
open_work_tree :: proc(w: ^Walker, root: string) -> (skipped: bool) {
	abs, aerr := os.get_absolute_path(root, w.alloc)
	if aerr != nil {
		if filepath.is_abs(root) {
			abs, aerr = filepath.clean(root, w.alloc)
		} else if cwd, cerr := os.get_working_directory(w.alloc); cerr == nil {
			abs, aerr = filepath.join({cwd, root}, w.alloc)
			delete(cwd, w.alloc)
		}
		if aerr != nil {
			return false
		}
	}
	defer delete(abs, w.alloc)

	trimmed := abs
	for len(trimmed) > 1 && os.is_path_separator(trimmed[len(trimmed) - 1]) {
		when ODIN_OS == .Windows {
			if len(trimmed) == 3 && trimmed[1] == ':' {
				break
			}
		}
		trimmed = trimmed[:len(trimmed) - 1]
	}

	top := trimmed
	found := false
	for {
		sep := path_join_sep(top)
		cand := strings.concatenate({top, sep, ".git"}, w.alloc)
		exists := os.exists(cand)
		delete(cand, w.alloc)
		if exists {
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

	rel_raw := strings.trim_left(trimmed[len(top):], "/\\")
	above_s, was_alloc := strings.replace_all(rel_raw, "\\", "/", w.alloc)
	if !was_alloc && above_s != "" {
		above_s = strings.clone(above_s, w.alloc)
	}
	w.above = above_s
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
		root_gi := strings.concatenate({top, top_sep, ".gitignore"}, w.alloc)
		read_ignores(w, root_gi, "")
		delete(root_gi, w.alloc)
	}
	for i := 0; i < len(w.above); i += 1 {
		if w.above[i] == '/' {
			prefix := w.above[:i]
			skipped ||= ignored(w, prefix, true)
			gi := strings.concatenate({top, top_sep, prefix, "/.gitignore"}, w.alloc)
			read_ignores(w, gi, prefix)
			delete(gi, w.alloc)
		}
	}
	return skipped || (w.above != "" && ignored(w, w.above, true))
}

@(private = "file")
read_git_core_ignorecase :: proc(config_path: string, alloc: runtime.Allocator) -> (val: bool, found: bool) {
	text, err := os.read_entire_file(config_path, alloc)
	if err != nil {
		return false, false
	}
	defer delete(text, alloc)
	s, section := string(text), ""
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
		if eq != "" && strings.equal_fold(strings.trim_space(key), "ignorecase") {
			tv := strings.trim_space(v)
			if strings.equal_fold(tv, "true") || tv == "1" || strings.equal_fold(tv, "yes") {
				val, found = true, true
			} else if strings.equal_fold(tv, "false") || tv == "0" || strings.equal_fold(tv, "no") {
				val, found = false, true
			}
		}
	}
	return val, found
}

@(private = "file")
read_git_excludesfile :: proc(config_path, home: string, alloc: runtime.Allocator) -> (string, bool) {
	text, err := os.read_entire_file(config_path, alloc)
	if err != nil {
		return "", false
	}
	defer delete(text, alloc)
	s, section := string(text), ""
	result := ""
	found := false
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
		key, eq, value := strings.partition(line, "=")
		if eq != "" && strings.equal_fold(strings.trim_space(key), "excludesfile") {
			path := strings.trim(strings.trim_space(value), "\"")
			if found {
				delete(result, alloc)
			}
			if strings.has_prefix(path, "~/") && home != "" {
				result = strings.concatenate({home, path[1:]}, alloc)
			} else {
				result = strings.clone(path, alloc)
			}
			found = true
		}
	}
	return result, found
}

// User's global git excludes file: `core.excludesFile` from `$GIT_CONFIG_GLOBAL` or `~/.gitconfig`,
// else `$XDG_CONFIG_HOME/git/ignore`, else `~/.config/git/ignore`.
@(private = "file")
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

@(private = "file")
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
@(private = "file")
read_ignores :: proc(w: ^Walker, path, base: string) {
	text, err := os.read_entire_file(path, w.alloc)
	if err != nil {
		return
	}
	base_owned := strings.clone(base, w.alloc) if base != "" else ""
	append(&w.ignore_files, Ignore_File{text = text, base = base_owned})

	s := string(text)
	if len(s) >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF {
		s = s[3:]
	}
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

@(private = "file")
under_work_tree :: proc(w: ^Walker, rel: string) -> (string, bool) {
	if w.above == "" {
		return rel, false
	}
	if rel == "" {
		return w.above, false
	}
	return strings.concatenate({w.above, "/", rel}, w.alloc), true
}

@(private = "file")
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
