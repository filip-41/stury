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
import "stury:lib/base/spell"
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
		if a.is_uri || a.path != "" {
			return true
		}
	}
	return false
}

@(private = "file", rodata)
DEFAULT_MOD_SEARCH := [3]string{"~/.jq", "$ORIGIN/../lib/jq", "$ORIGIN/../lib"}

@(private = "file")
Embed_Warning_Ctx :: struct {
	stderr_w: io.Writer,
	disp:     string,
}

@(private = "file")
cli_embed_warning_cb :: proc(data: rawptr, lang: query.Embed_Lang, line, col: int, message: string) {
	if data == nil { return }
	ctx := (^Embed_Warning_Ctx)(data)
	if ctx.stderr_w.procedure == nil { return }
	fmt.wprintf(ctx.stderr_w, "stury: %s warning (%s): %d:%d: %s\n", query.embed_lang_name(lang), ctx.disp, line, col, message)
}

@(private)
collect_names :: proc(items: []$T, alloc: runtime.Allocator) -> []string {
	if len(items) == 0 { return nil }
	out := make([]string, len(items), alloc)
	for it, i in items { out[i] = it.name }
	return out
}

@(private)
compile_jq_cmd :: proc(o: ^Options, stderr_w: io.Writer, alloc: runtime.Allocator, stdin_override: Maybe([]u8) = nil) -> (prog: ^jq.Program, ok: bool, code: int) {
	ft, has_f := o.filter.?
	filter_text, filter_raw, disp, filter_owned, lok := load_program_source(o.filter, has_f && o.from_file, ".", "<top-level>", stderr_w, alloc, stdin_override, trim = false)
	if !lok { return nil, false, EXIT_USAGE }
	defer if filter_owned { delete(filter_raw, alloc) }

	origin_dir, origin_owned := "", false
	if has_f && o.from_file && ft != "-" {
		raw_dir := filepath.dir(ft)
		if raw_dir == "" { raw_dir = "." }
		if abs_dir, aerr := os.get_absolute_path(raw_dir, alloc); aerr == nil {
			origin_dir, origin_owned = abs_dir, true
		} else {
			origin_dir = raw_dir
		}
	}

	exe_dir, exe_owned := "", false
	home_dir, home_owned := "", false
	if hd, h_own, hok := env_lookup_fast("HOME", alloc); hok {
		home_dir, home_owned = hd, h_own
	} else if up, u_own, uok := env_lookup_fast("USERPROFILE", alloc); uok {
		home_dir, home_owned = up, u_own
	}
	need_dirs := filter_needs_module_dirs(o, filter_text)
	if !need_dirs && home_dir != "" {
		// Load `$HOME/.jq` or `$HOME/jq/main.jq` when present (matching jq).
		if probe_dir_entry(home_dir, ".jq", alloc) || probe_dir_entry(home_dir, "jq/main.jq", alloc) {
			need_dirs = true
		}
	}
	if need_dirs {
		if ed, ed_err := os.get_executable_directory(alloc); ed_err == nil { exe_dir, exe_owned = ed, true }
		if origin_dir == "" {
			if cd, cd_err := os.get_working_directory(alloc); cd_err == nil { origin_dir, origin_owned = cd, true }
		}
	} else {
		if home_owned {
			delete(home_dir, alloc)
			home_owned = false
		}
		home_dir = ""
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
				if real, rok := canonical_or_abs_clean(d, alloc); rok {
					append(&owned_dirs, real)
					append(&resolved_dirs, real)
					continue
				}
			}
			append(&resolved_dirs, d)
		}
		search_list = resolved_dirs[:]
	}
	mods := jq.Modules{loader = {read = mod_read_hook, parse_json = engine.parse_json_hook}, search = search_list, origin = origin_dir, jq_origin = exe_dir, home = home_dir}
	embed_reg := stury.embed_registry(o.sq_shadowing_keywords)
	ew_ctx := Embed_Warning_Ctx{stderr_w = stderr_w, disp = disp}
	if stderr_w.procedure != nil {
		embed_reg.warning_cb = cli_embed_warning_cb
		embed_reg.warning_data = &ew_ctx
	}
	p, errs := jq.compile(filter_text, {variables = var_names[:], modules = mods, embed = &embed_reg}, alloc)
	if len(errs) > 0 {
		defer jq.destroy_program(p)
		for e in errs {
			if e.kind == .Located && len(e.src) > 0 {
				esrc, off := transmute([]u8)e.src, u64(max(e.loc.start, 0))
				fl := e.file if e.file != "" else disp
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
	if !has_named(o.vars[:], "__prog_args") {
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
	cands: [len(COMP_SUBCOMMANDS)]string = ---
	for sc, i in COMP_SUBCOMMANDS { cands[i] = sc.name }
	// Avoid noisy suggestions for short unrelated words (e.g. "foo" -> "fmt"); require distance <= 1.
	return spell.did_you_mean(arg, cands[:], max_dist = 1 if len(arg) <= 3 else 0)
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
	trim := true,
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
	fb: []u8
	rok: bool
	if ov, has_ov := stdin_override.?; ft == "-" && has_ov {
		cp, aerr := slice.clone(ov, alloc)
		if aerr != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return "", "", "", false, false
		}
		fb, rok = cp, true
	} else {
		fb, rok = read_path_or_stdin(ft, ft == "-", stderr_w, alloc)
	}
	if !rok { return "", "", "", false, false }
	disp = "<stdin>" if ft == "-" else ft
	if bytes.index_byte(fb, 0) >= 0 {
		delete(fb, alloc)
		if stderr_w.procedure != nil { fmt.wprintf(stderr_w, "stury: error: program file %s contains NUL bytes\n", disp) }
		return "", "", "", false, false
	}
	raw_owned = string(fb)
	return strings.trim_space(raw_owned) if trim else raw_owned, raw_owned, disp, true, true
}

@(private = "file")
report_filter_compile_err :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, label, disp, src: string, offset: int, msg: string, end_at: u64 = 0) {
	if ci_rep != nil {
		_ = ci_report_push(ci_rep, {
			code       = "filter.compile",
			rule_name  = "Filter compile error",
			level      = .Error,
			file       = disp,
			detail_key = msg,
			message    = msg,
			exit_code  = EXIT_COMPILE,
		})
	} else {
		print_located_error(stderr_w, label, disp, transmute([]u8)src, u64(max(offset, 0)), msg, end_at = end_at)
	}
}

@(private = "file")
compile_path_lang_cmd :: proc(
	o: ^Options,
	src_opt: Maybe(string),
	default_src, default_disp, err_label: string,
	compile_fn: proc(src: string, opts: $O, alloc: runtime.Allocator) -> ($P, $E),
	destroy_fn: proc(prog: P),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report = nil,
	stdin_override: Maybe([]u8) = nil,
) -> (prog: P, ok: bool, code: int) {
	src, raw, disp, owned, lok := load_program_source(src_opt, o.from_file, default_src, default_disp, stderr_w, alloc, stdin_override)
	if !lok { return nil, false, EXIT_USAGE }
	defer if owned { delete(raw, alloc) }
	p, cerr := compile_fn(src, O{max_depth = int(o.budget.depth)}, alloc)
	if cerr.kind != .None {
		report_filter_compile_err(ci_rep, stderr_w, err_label, disp, src, cerr.offset, cerr.message)
		destroy_fn(p)
		return nil, false, EXIT_COMPILE
	}
	return p, true, EXIT_OK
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
	return compile_path_lang_cmd(o, src_opt, default_src, "<jsonpath>", "stury: jsonpath error", stury.jsonpath_compile, stury.jsonpath_destroy, stderr_w, alloc, ci_rep, stdin_override)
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

	aux_names := collect_names(o.with_sources[:], alloc)
	defer delete(aux_names, alloc)
	vis_vars := collect_names(o.vars[:], alloc)
	defer delete(vis_vars, alloc)

	embed_reg := stury.embed_registry(o.sq_shadowing_keywords)
	ew_ctx := Embed_Warning_Ctx{stderr_w = stderr_w, disp = sql_disp}
	if stderr_w.procedure != nil {
		embed_reg.warning_cb = cli_embed_warning_cb
		embed_reg.warning_data = &ew_ctx
	}
	cerr: query.Compile_Error
	prog, cerr = stury.sql_compile(sql_src, {
		max_depth         = int(o.budget.depth),
		aux_names         = aux_names,
		visible_vars      = vis_vars,
		permissive        = o.null_missing_columns || (.Ragged in o.dsv_tolerate),
		allow_main_tables = allow_main_tables,
		embed             = &embed_reg,
	}, alloc)
	defer query.destroy_compile_error(&cerr)
	if cerr.kind != .None {
		report_filter_compile_err(ci_rep, stderr_w, "stury: sql error", sql_disp, sql_src, cerr.offset, cerr.message)
		stury.sql_destroy(prog)
		return nil, false, EXIT_COMPILE
	}
	return prog, true, EXIT_OK
}


@(private = "file")
Cli_Sq_Resolve_Ctx :: struct {
	no_file_refs: bool,
	lib_dirs:     []string,
	root_disp:    string,
	root_canon:   string,
	max_bytes:    u64,
}

@(private = "file")
cli_sq_try_file :: proc(
	cand: string,
	ctx: ^Cli_Sq_Resolve_Ctx,
	alloc: runtime.Allocator,
) -> (canon_id, disp_name, source_text, err_msg: string, found, failed: bool) {
	if len(cand) == 0 || !os.exists(cand) { return "", "", "", "", false, false }
	f, oerr := os.open(cand)
	if oerr != nil { return "", "", "", "", false, false }
	defer _ = os.close(f)
	fi, serr := os.fstat(f, alloc)
	if serr != nil { return "", "", "", "", false, false }
	if fi.type == .Directory {
		os.file_info_delete(fi, alloc)
		return "", "", "", "", false, false
	}
	sz := int(fi.size)
	os.file_info_delete(fi, alloc)
	if ctx.max_bytes > 0 && sz >= 0 && u64(sz) > ctx.max_bytes {
		return "", "", "", strings.clone("included sq file exceeds memory budget", alloc), false, true
	}
	ex := false
	raw, rok := read_open_file_heap(f, cand, sz, io.Writer{}, alloc, ctx.max_bytes, &ex)
	if !rok {
		if ex {
			return "", "", "", strings.clone("included sq file exceeds memory budget", alloc), false, true
		}
		return "", "", "", fmt.aprintf("cannot read included sq file '%s'", cand, allocator = alloc), false, true
	}
	canon, cok := canonical_or_abs_clean(cand, alloc)
	if !cok {
		canon = strings.clone(cand, alloc)
	}
	if len(ctx.root_canon) > 0 && canon == ctx.root_canon {
		delete(canon, alloc)
		canon = strings.clone(ctx.root_disp, alloc)
	}
	disp, disp_err := filepath.clean(cand, alloc)
	if disp_err != nil {
		disp = strings.clone(cand, alloc)
	}
	return canon, disp, string(raw), "", true, false
}

@(private = "file")
cli_sq_resolve :: proc(
	user: rawptr,
	from_file: string,
	include_path: string,
	alloc: runtime.Allocator,
) -> (canon_id, disp_name, source_text, err_msg: string, ok: bool) {
	ctx := (^Cli_Sq_Resolve_Ctx)(user)
	if ctx == nil || ctx.no_file_refs {
		return "", "", "", strings.clone("cannot resolve include: file references are disabled (--no-file-refs)", alloc), false
	}
	if strings.index_byte(include_path, 0) >= 0 {
		return "", "", "", strings.clone("include path contains NUL byte", alloc), false
	}
	need_ext := !strings.has_suffix(include_path, ".sq")
	inc_sq := strings.concatenate({include_path, ".sq"}, alloc) if need_ext else ""
	defer if len(inc_sq) > 0 { delete(inc_sq, alloc) }

	base_dir := "."
	if len(from_file) > 0 && from_file != "<sq>" && from_file != "-" {
		d := filepath.dir(from_file)
		if len(d) > 0 { base_dir = d }
	}
	try_dir :: proc(dir, rel, rel_sq: string, ctx: ^Cli_Sq_Resolve_Ctx, alloc: runtime.Allocator) -> (canon_id, disp_name, source_text, err_msg: string, found, failed: bool) {
		cand, cerr := filepath.join({dir, rel}, alloc)
		if cerr == nil {
			defer delete(cand, alloc)
			if cid, disp, src, em, fnd, fld := cli_sq_try_file(cand, ctx, alloc); fnd || fld {
				return cid, disp, src, em, fnd, fld
			}
		}
		if len(rel_sq) > 0 {
			cand2, cerr2 := filepath.join({dir, rel_sq}, alloc)
			if cerr2 == nil {
				defer delete(cand2, alloc)
				if cid, disp, src, em, fnd, fld := cli_sq_try_file(cand2, ctx, alloc); fnd || fld {
					return cid, disp, src, em, fnd, fld
				}
			}
		}
		return "", "", "", "", false, false
	}
	if filepath.is_abs(include_path) {
		if cid, disp, src, em, fnd, fld := cli_sq_try_file(include_path, ctx, alloc); fnd || fld {
			return cid, disp, src, em, fnd && !fld
		}
		if len(inc_sq) > 0 {
			if cid, disp, src, em, fnd, fld := cli_sq_try_file(inc_sq, ctx, alloc); fnd || fld {
				return cid, disp, src, em, fnd && !fld
			}
		}
		return "", "", "", fmt.aprintf("cannot find included sq file '%s'", include_path, allocator = alloc), false
	}
	if cid, disp, src, em, fnd, fld := try_dir(base_dir, include_path, inc_sq, ctx, alloc); fnd || fld {
		return cid, disp, src, em, fnd && !fld
	}
	for dir in ctx.lib_dirs {
		if len(dir) == 0 { continue }
		if cid, disp, src, em, fnd, fld := try_dir(dir, include_path, inc_sq, ctx, alloc); fnd || fld {
			return cid, disp, src, em, fnd && !fld
		}
	}
	return "", "", "", fmt.aprintf("cannot find included sq file '%s'", include_path, allocator = alloc), false
}

@(private)
compile_sq_cmd :: proc(
	o: ^Options,
	src_opt: Maybe(string),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	default_src := "input",
	ci_rep: ^CI_Report = nil,
	stdin_override: Maybe([]u8) = nil,
) -> (prog: ^stury.Sq_Program, ok: bool, code: int) {
	sq_src, sq_raw, sq_disp, sq_owned, lok := load_program_source(src_opt, o.from_file, default_src, "<sq>", stderr_w, alloc, stdin_override, trim = false)
	if !lok { return nil, false, EXIT_USAGE }
	defer if sq_owned { delete(sq_raw, alloc) }

	implicit_mode: stury.Sq_Body_Kind = .Expr
	if o.command == .Check {
		implicit_mode = .Check
	} else if o.command == .Edit {
		implicit_mode = .Update
	}
	root_canon := ""
	if o.from_file && sq_disp != "-" && sq_disp != "<sq>" && os.exists(sq_disp) {
		if rc, rok := canonical_or_abs_clean(sq_disp, alloc); rok {
			root_canon = rc
		}
	}
	defer if len(root_canon) > 0 { delete(root_canon, alloc) }
	res_ctx := Cli_Sq_Resolve_Ctx{
		no_file_refs = o.no_file_refs,
		lib_dirs     = o.lib_dirs[:],
		root_disp    = sq_disp,
		root_canon   = root_canon,
		max_bytes    = o.budget.memory,
	}
	sq_err_off := 0
	sq_err_span: stury.Sq_Span
	sq_err_file := ""
	sq_err_src := ""
	p, cerr, cmsg := stury.sq_compile(sq_src, {
		max_depth     = int(o.budget.depth),
		shadow_policy = o.sq_shadowing_keywords,
		implicit_mode = implicit_mode,
		source_name   = sq_disp,
		resolver      = {user = &res_ctx, resolve = cli_sq_resolve},
	}, alloc, err_offset = &sq_err_off, err_span = &sq_err_span, err_file = &sq_err_file, err_src = &sq_err_src)
	if cerr != .None {
		defer {
			if len(sq_err_file) > 0 { delete(sq_err_file, alloc) }
			if len(sq_err_src) > 0 { delete(sq_err_src, alloc) }
			if cmsg != "" { delete(cmsg, alloc) }
		}
		err_disp := sq_err_file if len(sq_err_file) > 0 else sq_disp
		err_text := sq_err_src if len(sq_err_src) > 0 else sq_src
		end_at := u64(sq_err_span.hi) if sq_err_span.hi > sq_err_span.lo else u64(0)
		report_filter_compile_err(ci_rep, stderr_w, "stury: sq error", err_disp, err_text, sq_err_off, cmsg, end_at = end_at)
		stury.sq_destroy(p)
		return nil, false, EXIT_COMPILE
	}
	if stderr_w.procedure != nil {
		snip_buf: [1024]u8
		for w in stury.sq_warnings(p) {
			wdisp := w.file if len(w.file) > 0 else sq_disp
			if sname, stext, sok := stury.sq_source_for(p, w.span); sok && len(stext) > 0 {
				if len(sname) > 0 { wdisp = sname }
				fmt.wprintf(stderr_w, "stury: sq warning (%s): %d:%d: %s\n", wdisp, w.line, w.col, w.message)
				end_at := u64(w.span.hi) if w.span.hi > w.span.lo else u64(0)
				if snip, ok_s := error_snippet(snip_buf[:], transmute([]u8)stext, u64(max(w.span.lo, 0)), end_at = end_at); ok_s {
					_, _ = io.write_string(stderr_w, snip)
				}
			} else {
				fmt.wprintf(stderr_w, "stury: sq warning (%s): %d:%d: %s\n", wdisp, w.line, w.col, w.message)
			}
		}
		if stury.sq_uses_inputs(p) && !o.slurp && !o.null_input {
			fmt.wprintf(stderr_w, "stury: sq warning (%s): 'inputs' is empty without -s/--slurp\n", sq_disp)
		}
		ref_spans := stury.sq_referenced_source_spans(p)
		for src_name, i in stury.sq_referenced_sources(p) {
			if stury.sq_has_declared_source(p, src_name) { continue }
			found_with := false
			for ws in o.with_sources {
				if ws.name == src_name { found_with = true; break }
			}
			if !found_with {
				if i < len(ref_spans) {
					sp := ref_spans[i]
					if sname, stext, sok := stury.sq_source_for(p, sp); sok && len(stext) > 0 {
						rdisp := sname if len(sname) > 0 else sq_disp
						end_at := u64(sp.hi) if sp.hi > sp.lo else u64(0)
						line, col, snip := locate_error_snippet(transmute([]u8)stext, nil, u64(max(sp.lo, 0)), 0, 0, true, snip_buf[:], end_at = end_at)
						fmt.wprintf(stderr_w, "stury: sq warning (%s): %d:%d: unknown source 'sources.%s' (not declared with 'source' or '--with')\n", rdisp, line, col, src_name)
						if snip != "" { _, _ = io.write_string(stderr_w, snip) }
						continue
					}
				}
				fmt.wprintf(stderr_w, "stury: sq warning (%s): unknown source 'sources.%s' (not declared with 'source' or '--with')\n", sq_disp, src_name)
			}
		}
	}
	return p, true, EXIT_OK
}

@(private)
compile_xpath_cmd :: proc(
	o: ^Options,
	src_opt: Maybe(string),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	stdin_override: Maybe([]u8) = nil,
) -> (prog: ^stury.Xpath_Program, ok: bool, code: int) {
	prog, ok, code = compile_path_lang_cmd(o, src_opt, ".", "<xpath>", "stury: xpath error", stury.xpath_compile, stury.xpath_destroy, stderr_w, alloc, nil, stdin_override)
	if !ok || prog == nil {
		return prog, ok, code
	}
	for step in prog.steps {
		if len(step.prefix) == 0 || step.prefix == "xml" {
			continue
		}
		bound := false
		for b in o.xpath_ns {
			if b.prefix == step.prefix { bound = true; break }
		}
		if !bound {
			for b in prog.namespaces {
				if b.prefix == step.prefix { bound = true; break }
			}
		}
		if !bound {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: xpath error: unbound XPath namespace prefix %q (bind it with --xpath-ns %s=URI)\n", step.prefix, step.prefix)
			}
			stury.xpath_destroy(prog)
			return nil, false, EXIT_COMPILE
		}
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
	res, cerr := prov.compile({src = css_src, allocator = alloc})
	defer query.destroy_compile_error(&cerr)
	if cerr.kind != .None {
		report_filter_compile_err(nil, stderr_w, "stury: css error", css_disp, css_src, cerr.offset, cerr.message)
		if res.handle != nil { prov.destroy(res.handle, alloc) }
		return nil, false, EXIT_COMPILE
	}
	return res.handle, true, EXIT_OK
}
