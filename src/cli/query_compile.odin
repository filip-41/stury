package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/query"
import "stury:stury"

@(private = "file")
mod_read_hook :: proc(_: rawptr, path: string, alloc: runtime.Allocator) -> (string, bool) {
	b, ok := read_path_or_stdin(path, false, io.Writer{}, alloc)
	return string(b), ok
}

@(private = "file")
filter_needs_module_dirs :: proc(o: ^Options, filter_text: string) -> bool {
	if len(o.lib_dirs) > 0 { return true }
	return strings.contains(filter_text, "import") ||
		strings.contains(filter_text, "include") ||
		strings.contains(filter_text, "modulemeta") ||
		strings.contains(filter_text, "get_prog_origin") ||
		strings.contains(filter_text, "get_jq_origin") ||
		strings.contains(filter_text, "get_search_list")
}

@(private)
plan_has_uri_aux :: proc "contextless" (plan: ^query.Plan) -> bool {
	if plan == nil {
		return false
	}
	for a in plan.aux {
		if a.is_uri {
			return true
		}
	}
	return false
}

@(private = "file", rodata)
DEFAULT_MOD_SEARCH := [3]string{"~/.jq", "$ORIGIN/../lib/jq", "$ORIGIN/../lib"}

@(private = "file")
read_filter_source :: proc(path: string, stdin_override: Maybe([]u8), stderr_w: io.Writer, alloc: runtime.Allocator) -> (raw: []u8, ok: bool) {
	if path == "-" {
		if ov, has_ov := stdin_override.?; has_ov {
			cp, aerr := make([]u8, len(ov), alloc)
			if aerr != nil {
				if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
				return nil, false
			}
			copy(cp, ov)
			return cp, true
		}
		return read_path_or_stdin(path, true, stderr_w, alloc)
	}
	return read_path_or_stdin(path, false, stderr_w, alloc)
}

compile_jq_cmd :: proc(o: ^Options, stderr_w: io.Writer, alloc: runtime.Allocator, stdin_override: Maybe([]u8) = nil) -> (prog: ^jq.Program, ok: bool, code: int) {
	ft, has_f := o.filter.?
	filter_text, filter_owned := ft if has_f else ".", false
	origin_dir, origin_owned := "", false
	if has_f && o.from_file {
		fb, rok := read_filter_source(ft, stdin_override, stderr_w, alloc)
		if !rok { return nil, false, EXIT_USAGE }
		if bytes.index_byte(fb, 0) >= 0 {
			delete(fb, alloc)
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: program file contains NUL bytes") }
			return nil, false, EXIT_USAGE
		}
		filter_text, filter_owned = string(fb), true
		if ft != "-" {
			raw_dir := filepath.dir(ft)
			if raw_dir == "" { raw_dir = "." }
			if abs_dir, aerr := os.get_absolute_path(raw_dir, alloc); aerr == nil {
				origin_dir, origin_owned = abs_dir, true
			} else {
				origin_dir = raw_dir
			}
		}
	}
	defer if filter_owned { delete(filter_text, alloc) }

	exe_dir, exe_owned := "", false
	home_dir, home_owned := "", false
	if hd, hok := os.lookup_env("HOME", alloc); hok {
		home_dir, home_owned = hd, true
	} else if up, uok := os.lookup_env("USERPROFILE", alloc); uok {
		home_dir, home_owned = up, true
	}
	need_dirs := filter_needs_module_dirs(o, filter_text)
	if !need_dirs && home_dir != "" {
		// Load `$HOME/.jq` or `$HOME/jq/main.jq` when present (matching jq).
		if p1, e1 := filepath.join({home_dir, ".jq"}, alloc); e1 == nil {
			if os.exists(p1) { need_dirs = true }
			delete(p1, alloc)
		}
		if !need_dirs {
			if p2, e2 := filepath.join({home_dir, "jq", "main.jq"}, alloc); e2 == nil {
				if os.exists(p2) { need_dirs = true }
				delete(p2, alloc)
			}
		}
	}
	if need_dirs {
		if ed, ed_err := os.get_executable_directory(alloc); ed_err == nil { exe_dir, exe_owned = ed, true }
		if origin_dir == "" {
			if cd, cd_err := os.get_working_directory(alloc); cd_err == nil { origin_dir, origin_owned = cd, true }
		}
	} else if home_owned {
		delete(home_dir, alloc)
		home_dir, home_owned = "", false
	}
	defer {
		if exe_owned { delete(exe_dir, alloc) }
		if origin_owned { delete(origin_dir, alloc) }
		if home_owned { delete(home_dir, alloc) }
	}

	var_names := make([dynamic]string, 0, len(o.vars) + len(o.with_sources) + 2, alloc)
	defer delete(var_names)
	append(&var_names, "ARGS", "JQ_BUILD_CONFIGURATION")
	for vs in o.vars { if !slice.contains(var_names[:], vs.name) { append(&var_names, vs.name) } }
	for ws in o.with_sources { if !slice.contains(var_names[:], ws.name) { append(&var_names, ws.name) } }

	resolved_dirs: [dynamic]string
	owned_dirs: [dynamic]string
	defer {
		for s in owned_dirs { delete(s, alloc) }
		delete(owned_dirs)
		delete(resolved_dirs)
	}
	search_list := DEFAULT_MOD_SEARCH[:]
	if len(o.lib_dirs) > 0 {
		resolved_dirs = make([dynamic]string, 0, len(o.lib_dirs), alloc)
		owned_dirs = make([dynamic]string, 0, len(o.lib_dirs), alloc)
		for d in o.lib_dirs {
			if !strings.has_prefix(d, "~") && !strings.has_prefix(d, "$ORIGIN") && os.exists(d) {
				if real, rok := canonical_path_of(d, alloc); rok && real != "" {
					append(&owned_dirs, real)
					append(&resolved_dirs, real)
					continue
				}
				if abs_d, aerr := os.get_absolute_path(d, alloc); aerr == nil && abs_d != "" {
					clean_d, cerr := filepath.clean(abs_d, alloc)
					delete(abs_d, alloc)
					if cerr == nil && clean_d != "" {
						append(&owned_dirs, clean_d)
						append(&resolved_dirs, clean_d)
						continue
					}
					if cerr == nil { delete(clean_d, alloc) }
				}
			}
			append(&resolved_dirs, d)
		}
		search_list = resolved_dirs[:]
	}
	mods := jq.Modules{loader = {read = mod_read_hook, parse_json = engine.parse_json_hook}, search = search_list, origin = origin_dir, jq_origin = exe_dir, home = home_dir}
	embed_reg := stury.embed_registry()
	with_joins := len(o.with_sources) > 0
	p: ^jq.Program; errs: []jq.Compile_Error
	if with_joins { p, errs = jq.compile_with_joins(filter_text, {variables = var_names[:], modules = mods, embed = &embed_reg}, alloc) } else { p, errs = jq.compile(filter_text, {variables = var_names[:], modules = mods, embed = &embed_reg}, alloc) }
	if len(errs) > 0 {
		defer jq.destroy_program(p)
		for e in errs {
			if e.kind == .Located && len(e.src) > 0 {
				esrc, off := transmute([]u8)e.src, u64(max(e.loc.start, 0))
				if with_joins && e.file == "" && len(e.src) == len(filter_text) + len(jq.JOIN_STDLIB) {
					join_len := len(jq.JOIN_STDLIB)
					if ins := strings.index(e.src, jq.JOIN_STDLIB); ins >= 0 && ins <= len(filter_text) && e.src[:ins] == filter_text[:ins] && e.src[ins + join_len:] == filter_text[ins:] {
						raw_off := max(e.loc.start, 0)
						esrc = transmute([]u8)filter_text
						off = u64(raw_off - join_len if raw_off >= ins + join_len else ins if raw_off > ins else raw_off)
					}
				}
				fl := e.file if e.file != "" else (("<stdin>" if ft == "-" else ft) if (has_f && o.from_file) else "<top-level>")
				print_located_error(stderr_w, "jq: error", fl, esrc, off, e.msg)
			} else if e.kind == .Raw {
				fmt.wprintf(stderr_w, "%s\n", e.msg)
			} else {
				m := jq.locate(e, alloc)
				fmt.wprintf(stderr_w, "jq: error: %s\n", m)
				if raw_data(m) != raw_data(e.msg) {
					delete(m, alloc)
				}
			}
		}
		fmt.wprintf(stderr_w, "jq: %d compile error%s\n", len(errs), "" if len(errs) == 1 else "s")
		if o.command == .Run && !o.from_file && has_f && stderr_w.procedure != nil {
			emit_jq_compile_hints(ft, stderr_w)
		}
		return nil, false, EXIT_COMPILE
	}
	if !has_var_spec(o.vars[:], "__prog_args") {
		if used := jq.used_globals_of(p, alloc); len(used) > 0 {
			leaks := len(used) > 1 && used[1]
			delete(used, alloc)
			if leaks {
				jq.destroy_program(p)
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "jq: error: $__prog_args is not defined")
					fmt.wprintln(stderr_w, "jq: 1 compile error")
				}
				return nil, false, EXIT_COMPILE
			}
		}
	}
	return p, true, EXIT_OK
}

@(private = "file")
is_bare_subcmd_word :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 24 { return false }
	c0 := s[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z')) { return false }
	for b in transmute([]u8)s[1:] {
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_') {
			return false
		}
	}
	return true
}

@(private = "file")
suggest_subcommand :: proc "contextless" (arg: string) -> string {
	if !is_bare_subcmd_word(arg) { return "" }
	if len(arg) <= 3 {
		// Avoid noisy suggestions for short unrelated words (e.g. "foo" -> "fmt"); require distance <= 1.
		for c in SUBCMD_NAMES {
			if abs(len(arg) - len(c)) > 1 { continue }
			if tty_hint_edit_dist(arg, c, fold_case = true) <= 1 {
				return c
			}
		}
		return ""
	}
	return engine.did_you_mean(arg, SUBCMD_NAMES[:])
}

@(private = "file")
looks_like_file_arg :: proc(arg: string) -> bool {
	if len(arg) == 0 || arg == "." || arg == ".." { return false }
	if os.exists(arg) { return true }
	if arg[0] == '.' { return false }
	if _, _, ok := detect_path_format(arg); ok { return true }
	if strings.contains_any(arg, "/\\") && len(filepath.ext(arg)) > 1 { return true }
	return false
}

@(private = "file")
emit_jq_compile_hints :: proc(arg: string, stderr_w: io.Writer) {
	if looks_like_file_arg(arg) {
		fmt.wprintf(stderr_w, "stury: hint: %q looks like a file, not a filter; did you mean a filter? try: stury . %s\n", arg, arg)
		return
	}
	if cand := suggest_subcommand(arg); cand != "" && cand != arg {
		fmt.wprintf(stderr_w, "stury: hint: unknown subcommand %q; did you mean %q?\n", arg, cand)
	}
}

@(private = "file")
load_program_source :: proc(
	src_opt: Maybe(string),
	from_file: bool,
	default_src, default_disp: string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	stdin_override: Maybe([]u8) = nil,
) -> (src, raw_owned, disp: string, owned, ok: bool) {
	ft, has_f := src_opt.?
	if !from_file {
		s := ft if has_f else default_src
		return s, "", default_disp, false, true
	}
	if !has_f {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: -f/--from-file requires a filename") }
		return "", "", "", false, false
	}
	fb, rok := read_filter_source(ft, stdin_override, stderr_w, alloc)
	if !rok { return "", "", "", false, false }
	if bytes.index_byte(fb, 0) >= 0 {
		delete(fb, alloc)
		if stderr_w.procedure != nil { fmt.wprintf(stderr_w, "stury: error: program file %s contains NUL bytes\n", "<stdin>" if ft == "-" else ft) }
		return "", "", "", false, false
	}
	raw_owned = string(fb)
	return strings.trim_space(raw_owned), raw_owned, "<stdin>" if ft == "-" else ft, true, true
}

@(private)
compile_jsonpath_cmd :: proc(
	o: ^Options,
	src_opt: Maybe(string),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	default_src := "$",
	ci_rep: ^CI_Report = nil,
	stdin_override: Maybe([]u8) = nil,
) -> (prog: ^stury.Jsonpath_Program, ok: bool, code: int) {
	jp_src, jp_raw, jp_disp, jp_owned, lok := load_program_source(src_opt, o.from_file, default_src, "<jsonpath>", stderr_w, alloc, stdin_override)
	if !lok { return nil, false, EXIT_USAGE }
	defer if jp_owned { delete(jp_raw, alloc) }

	p, cerr := stury.jsonpath_compile(jp_src, {max_depth = int(o.budget.depth)}, alloc)
	prog = p
	if cerr.kind != .None {
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {
				code       = "filter.compile",
				rule_name  = "Filter compile error",
				level      = .Error,
				file       = jp_disp,
				detail_key = cerr.message,
				message    = cerr.message,
				exit_code  = EXIT_COMPILE,
			})
		} else {
			print_located_error(stderr_w, "stury: jsonpath error", jp_disp, transmute([]u8)jp_src, u64(max(cerr.offset, 0)), cerr.message)
		}
		stury.jsonpath_destroy(prog)
		return nil, false, EXIT_COMPILE
	}
	return prog, true, EXIT_OK
}

@(private)
compile_sql_cmd :: proc(
	o: ^Options,
	src_opt: Maybe(string),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	default_src := "SELECT * FROM _",
	ci_rep: ^CI_Report = nil,
	stdin_override: Maybe([]u8) = nil,
	allow_main_tables: []string = nil,
) -> (prog: ^stury.Sql_Program, ok: bool, code: int) {
	sql_src, sql_raw, sql_disp, sql_owned, lok := load_program_source(src_opt, o.from_file, default_src, "<sql>", stderr_w, alloc, stdin_override)
	if !lok { return nil, false, EXIT_USAGE }
	defer if sql_owned { delete(sql_raw, alloc) }

	aux_names: []string
	if len(o.with_sources) > 0 {
		aux_names = make([]string, len(o.with_sources), alloc)
		for ws, i in o.with_sources { aux_names[i] = ws.name }
	}
	defer delete(aux_names, alloc)
	vis_vars: []string
	if len(o.vars) > 0 {
		vis_vars = make([]string, len(o.vars), alloc)
		for vs, i in o.vars { vis_vars[i] = vs.name }
	}
	defer delete(vis_vars, alloc)

	cerr: stury.Sql_Compile_Error
	prog, cerr = stury.sql_compile(sql_src, {
		max_depth         = int(o.budget.depth),
		aux_names         = aux_names,
		visible_vars      = vis_vars,
		permissive        = o.permissive,
		allow_main_tables = allow_main_tables,
	}, alloc)
	defer stury.sql_destroy_compile_error(&cerr)
	if cerr.kind != .None {
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {
				code       = "filter.compile",
				rule_name  = "Filter compile error",
				level      = .Error,
				file       = sql_disp,
				detail_key = cerr.message,
				message    = cerr.message,
				exit_code  = EXIT_COMPILE,
			})
		} else {
			print_located_error(stderr_w, "stury: sql error", sql_disp, transmute([]u8)sql_src, u64(max(cerr.offset, 0)), cerr.message)
		}
		stury.sql_destroy(prog)
		return nil, false, EXIT_COMPILE
	}
	return prog, true, EXIT_OK
}

@(private)
compile_xpath_cmd :: proc(
	o: ^Options,
	src_opt: Maybe(string),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	stdin_override: Maybe([]u8) = nil,
) -> (prog: ^stury.Xpath_Program, ok: bool, code: int) {
	xp_src, xp_raw, xp_disp, xp_owned, lok := load_program_source(src_opt, o.from_file, ".", "<xpath>", stderr_w, alloc, stdin_override)
	if !lok { return nil, false, EXIT_USAGE }
	defer if xp_owned { delete(xp_raw, alloc) }

	p, cerr := stury.xpath_compile(xp_src, {max_depth = int(o.budget.depth)}, alloc)
	prog = p
	if cerr.kind != .None {
		print_located_error(stderr_w, "stury: xpath error", xp_disp, transmute([]u8)xp_src, u64(max(cerr.offset, 0)), cerr.message)
		stury.xpath_destroy(prog)
		return nil, false, EXIT_COMPILE
	}
	return prog, true, EXIT_OK
}

@(private)
compile_css_cmd :: proc(
	o: ^Options,
	src_opt: Maybe(string),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	stdin_override: Maybe([]u8) = nil,
) -> (handle: rawptr, ok: bool, code: int) {
	css_src, css_raw, css_disp, css_owned, lok := load_program_source(src_opt, o.from_file, "*", "<css>", stderr_w, alloc, stdin_override)
	if !lok { return nil, false, EXIT_USAGE }
	defer if css_owned { delete(css_raw, alloc) }

	prov := engine.css_embed_provider()
	res, cerr := prov.compile(prov.ctx, {src = css_src, allocator = alloc})
	if cerr.kind != .None {
		print_located_error(stderr_w, "stury: css error", css_disp, transmute([]u8)css_src, u64(max(cerr.offset, 0)), cerr.message)
		if cerr.message_owned && len(cerr.message) > 0 {
			delete(cerr.message, cerr.allocator if cerr.allocator.procedure != nil else alloc)
		}
		if res.handle != nil {
			prov.destroy(prov.ctx, res.handle, alloc)
		}
		return nil, false, EXIT_COMPILE
	}
	return res.handle, true, EXIT_OK
}
