// Deterministic directory walking, gitignore-syntax `-g`/`--glob` filtering, `.gitignore`
// honouring inside git work trees, and `--files-from` list expansion.
//
// All state lives in explicit structs (`Walker`, `Walk_Result`) backed by an explicit
// `runtime.Allocator`, with no package-global mutable state.

package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:engine"

@(private)
DEFAULT_IGNORE_CASE :: ODIN_OS == .Darwin || ODIN_OS == .Windows
MAX_WALK_DEPTH :: 256

@(private)
Walk_Entry_Kind :: enum u8 {
	Unknown,
	File,
	Dir,
	Other,
}

@(private)
Walk_Dir_Entry :: struct {
	name: string,
	kind: Walk_Entry_Kind,
}

@(private)
walk_entries_delete :: proc(entries: ^[dynamic]Walk_Dir_Entry, alloc: runtime.Allocator) {
	for e in entries^ { delete(e.name, alloc) }
	delete(entries^)
}

// A glob in gitignore(5) syntax: `*` and `?` within a segment, `[...]` a character class,
// `**` across directories. Leading `!` negates, trailing `/` matches directories only, and a
// leading or internal `/` anchors the pattern to the walk root (or ignore file's directory).
@(private)
Glob :: struct {
	pattern:  string,
	negated:  bool,
	dir_only: bool,
	anchored: bool,
}

@(private)
Walk_Filter_Hit :: struct {
	path:       string,
	filter_idx: int,
}

@(private)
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

@(private, optimization_mode = "favor_size")
is_vcs_dir :: proc "contextless" (name: string) -> bool {
	for v in VCS_DIRS {
		if name == v { return true }
	}
	return false
}

@(private)
Ignore_Rule :: struct {
	glob: Glob,
	base: string, // borrows from `Ignore_File.base`
}

@(private)
Ignore_File :: struct {
	text: []u8,
	base: string,
}

@(private)
Walker :: struct {
	globs:         []Glob,
	includes:      bool,
	has_from:      bool,
	from_spec:     engine.Spec,
	from_framing:  engine.Framing,
	seq:            bool,
	in_place:       bool,
	accept_any_ext: bool,
	compress:       Compress_Mode,
	use_ignore:    bool,
	ignore_case:   bool,
	in_work_tree:  bool,
	above:         string, // walk root relative to git work tree root (owned when non-empty)
	cfg:           ^Project_Config,
	cfg_inc_pos:   bool,
	collect_fltrs: bool,
	in_cfg_root:   bool,
	cfg_above:     string, // walk root relative to cfg.root_dir (owned when non-empty)
	ignores:       [dynamic]Ignore_Rule,
	ignore_files:  [dynamic]Ignore_File,
	out:           ^Walk_Result,
	alloc:         runtime.Allocator,
}

@(optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
can_walk_command :: proc "contextless" (cmd: Command, sv: Schema_Verb) -> bool {
	#partial switch cmd {
	case .Run, .Check, .Fmt, .Edit, .Inspect:
		return true
	case .Schema:
		return sv == .Infer || sv == .Check
	}
	return false
}

@(private, optimization_mode = "favor_size")
walk_is_unlisted :: proc(o: ^Options, path: string) -> bool {
	if o == nil || o.unlisted == nil {
		return false
	}
	return path in o.unlisted^
}

@(private, optimization_mode = "favor_size")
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

// Resolves `o.files` and `--files-from` into `wr`, expanding directories recursively in deterministic
// byte order. Returns false (having reported the error to `stderr_w`) on usage or list-open errors.
@(private, optimization_mode = "favor_size")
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

		if o.files_from == "-" || o.in_place {
			for p in named {
				if p == "-" {
					if stderr_w.procedure != nil {
						if o.files_from == "-" {
							fmt.wprintln(stderr_w, "stury: --files-from - reads the list of files from standard input, which then holds no input")
						} else {
							fmt.wprintln(stderr_w, "stury: --in-place cannot rewrite stdin (-)")
						}
					}
					return false
				}
			}
		}
	}

	if o.in_place && !o.recursive {
		for p in named {
			if p != "-" && os.is_dir(p) {
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: error: --in-place on a directory requires --recursive (pass --yes to skip confirmation)")
				}
				return false
			}
		}
	}
	is_check := o.command == .Check || (o.command == .Schema && o.schema_verb == .Check)
	// `--no-ignore` disables gitignore/ignore files only; `[files].exclude` from `stury.toml` stays active.
	wr^ = walk_paths(named[:], o.globs[:], o.has_from, o.from_spec, o.from_framing, !o.no_ignore, alloc, o.seq, o.in_place, o.project_config, is_check, o.compress)
	if has_list {
		wr.walked = true
	}
	return true
}

// Walks `named` paths, expanding directories recursively according to `globs`, `--from`, and
// git ignore rules (when `use_ignore`). Every string in the returned `Walk_Result` is owned by it
// and freed by `walk_result_destroy`.
@(optimization_mode = "favor_size")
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
	collect_filters := false,
	compress := Compress_Mode.None,
	accept_any_ext := false,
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
		seq            = seq,
		in_place       = in_place,
		accept_any_ext = accept_any_ext,
		compress       = compress,
		use_ignore    = use_ignore,
		ignore_case   = DEFAULT_IGNORE_CASE,
		cfg           = cfg if has_cfg else nil,
		cfg_inc_pos   = has_positive_glob(cfg.files.include) if has_cfg else false,
		collect_fltrs = collect_filters && has_cfg && len(cfg.filters) > 0,
		ignores       = make([dynamic]Ignore_Rule, alloc),
		ignore_files  = make([dynamic]Ignore_File, alloc),
		out           = &wr,
		alloc         = alloc,
	}
	reset_root :: proc(w: ^Walker) {
		pop_ignores(w, 0, 0)
		if w.above != "" { delete(w.above, w.alloc); w.above = "" }
		if w.cfg_above != "" { delete(w.cfg_above, w.alloc); w.cfg_above = "" }
		w.in_work_tree = false
		w.in_cfg_root = false
		w.ignore_case = DEFAULT_IGNORE_CASE
	}
	defer {
		reset_root(&w)
		delete(w.ignores)
		delete(w.ignore_files)
	}

	for path in named {
		is_d := false
		if path != "-" {
			is_d, _ = stat_is_dir(path, alloc)
		}
		if is_d {
			wr.walked = true
			wr.walked_dir = true
			reset_root(&w)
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
			reset_root(&w)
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

// Follows symlinks via `stat`; returns `(is_dir, ok)` where `ok` is false if `stat` failed.
@(private, optimization_mode = "favor_size")
stat_is_dir :: proc(path: string, alloc: runtime.Allocator) -> (is_dir, ok: bool) {
	fi, err := os.stat(path, alloc)
	if err != nil { return false, false }
	is_dir = fi.type == .Directory
	os.file_info_delete(fi, alloc)
	return is_dir, true
}

@(private = "file", optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
walk_resolve_unknown_kinds :: proc(dir, sep: string, entries: []Walk_Dir_Entry, alloc: runtime.Allocator) {
	for &e in entries {
		if e.kind != .Unknown { continue }
		full, cerr := strings.concatenate({dir, sep, e.name}, alloc)
		if cerr != nil {
			e.kind = .Other
			continue
		}
		info, lerr := os.lstat(full, alloc)
		delete(full, alloc)
		if lerr != nil {
			e.kind = .Other
		} else {
			#partial switch info.type {
			case .Regular:   e.kind = .File
			case .Directory: e.kind = .Dir
			case:            e.kind = .Other
			}
			os.file_info_delete(info, alloc)
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
walk_is_ignored :: proc(w: ^Walker, sub: string, is_dir: bool) -> bool {
	if !w.use_ignore || len(w.ignores) == 0 { return false }
	wt_path := sub
	wt_owned := false
	if w.in_work_tree {
		wt_path, wt_owned = join_rel(w.above, sub, w.alloc)
	}
	defer if wt_owned { delete(wt_path, w.alloc) }
	return ignored(w, wt_path, is_dir)
}

@(private = "file", optimization_mode = "favor_size")
walk_dir :: proc(w: ^Walker, dir, rel: string, depth: int) {
	entries, err := walk_list_dir(dir, w.alloc)
	if err != nil {
		kept := strings.clone(dir, w.alloc)
		if kept not_in w.out.unlisted {
			w.out.unlisted[kept] = err
		}
		append(&w.out.files, kept)
		return
	}
	defer walk_entries_delete(&entries, w.alloc)

	sep := path_join_sep(dir)

	// Resolve DT_UNKNOWN entries via lstat (no symlink following) before sorting so directory
	// entries always sort with their trailing `/` byte.
	walk_resolve_unknown_kinds(dir, sep, entries[:], w.alloc)

	base_sort.by(entries[:], walk_before)

	rules_mark := len(w.ignores)
	files_mark := len(w.ignore_files)
	defer pop_ignores(w, rules_mark, files_mark)

	if w.use_ignore {
		mask: [len(IGNORE_FILE_NAMES)]bool
		for e in entries {
			if e.kind != .File {
				continue
			}
			for name, i in IGNORE_FILE_NAMES {
				if e.name == name {
					mask[i] = w.in_work_tree if i == 0 else true
					break
				}
			}
		}
		if mask[0] || mask[1] || mask[2] {
			base_rel, base_owned := rel, false
			if w.in_work_tree {
				base_rel, base_owned = join_rel(w.above, rel, w.alloc)
			}
			defer if base_owned { delete(base_rel, w.alloc) }
			read_dir_ignores(w, dir, sep, base_rel, mask)
		}
	}

	for e in entries {
		if e.kind != .Dir && e.kind != .File {
			continue
		}
		sub, sub_owned := join_rel(rel, e.name, w.alloc)
		defer if sub_owned { delete(sub, w.alloc) }

		if e.kind == .Dir {
			if is_vcs_dir(e.name) || walk_is_ignored(w, sub, true) || last_negated(w.globs, sub) {
				continue
			}
			if w.in_cfg_root && len(w.cfg.files.exclude) > 0 {
				cfg_sub, cfg_owned := join_rel(w.cfg_above, sub, w.alloc)
				is_ex := cfg_dir_excluded(w.cfg.files.exclude, cfg_sub)
				if cfg_owned { delete(cfg_sub, w.alloc) }
				if is_ex { continue }
			}
			if depth >= MAX_WALK_DEPTH { continue }
			child_dir := strings.concatenate({dir, sep, e.name}, w.alloc)
			walk_dir(w, child_dir, sub, depth + 1)
			delete(child_dir, w.alloc)
		} else {
			if walk_is_ignored(w, sub, false) { continue }
			cfg_sub := ""
			cfg_owned := false
			if w.in_cfg_root {
				cfg_sub, cfg_owned = join_rel(w.cfg_above, sub, w.alloc)
			}
			defer if cfg_owned { delete(cfg_sub, w.alloc) }
			if w.in_cfg_root && len(w.cfg.files.exclude) > 0 && cfg_glob_list_matches(w.cfg.files.exclude, cfg_sub, false) {
				continue
			}
			glob_hit := cli_glob_match_file(w.globs, sub)
			if w.collect_fltrs && w.in_cfg_root {
				sp, fr, fmt_ok := walk_file_format(w, e.name, cfg_sub)
				if !fmt_ok {
					if glob_hit == .Include || glob_hit == .Dir_Match || (glob_hit == .None && !w.includes) {
						if fidx, matched := walk_match_filter_rel(w.cfg, cfg_sub); matched {
							append(&w.out.filter_files, Walk_Filter_Hit{
								path       = strings.concatenate({dir, sep, e.name}, w.alloc),
								filter_idx = fidx,
							})
							continue
						}
					}
					if !walk_reads_with_fmt(w, glob_hit, e.name, cfg_sub, sp, fr, false) { continue }
				} else if !walk_reads_with_fmt(w, glob_hit, e.name, cfg_sub, sp, fr, true) {
					continue
				}
			} else if !walk_reads(w, glob_hit, e.name, cfg_sub) {
				continue
			}
			append(&w.out.files, strings.concatenate({dir, sep, e.name}, w.alloc))
		}
	}
}

@(private, optimization_mode = "favor_size")
join_rel :: proc(rel, name: string, alloc: runtime.Allocator) -> (string, bool) {
	if rel == "" { return name, false }
	if name == "" { return rel, false }
	return strings.concatenate({rel, "/", name}, alloc), true
}

// Byte-order comparator where directories compare as `name + "/"`, placing a directory's subtree
// at its exact full-path byte order among siblings.
@(private = "file", optimization_mode = "favor_size")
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
