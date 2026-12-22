package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

@(private)
destroy_cli_preloaded :: proc(sh: ^Shared_Query_State, a: runtime.Allocator) {
	if sh.preloaded_borrowed {
		sh.cli_vars = nil
		sh.cli_pos = nil
		sh.cli_env = nil
		return
	}
	for &pv, i in sh.cli_vars {
		if pv.has_doc { tape.destroy_document(&pv.doc) }
		for &sd in pv.doc_list { tape.destroy_document(&sd) }
		delete(pv.doc_list, a)
		if sh.cli_var_owned[i] { delete(pv.text, a) }
	}
	delete(sh.cli_vars, a)
	delete(sh.cli_var_owned, a)
	for &pp in sh.cli_pos {
		if pp.has_doc { tape.destroy_document(&pp.doc) }
	}
	delete(sh.cli_pos, a)
	for e in sh.cli_env { delete(e, a) }
	delete(sh.cli_env, a)
}

@(private = "file")
build_json_arg :: proc(raw, lbl_prefix: string, budget: tape.Budget, alloc: runtime.Allocator) -> (tape.Document, string) {
	raw_b := transmute([]u8)raw
	doc, derr := engine.build(raw_b, engine.spec_of_id(.Json), {budget = budget}, alloc)
	if derr != nil {
		lbl := fmt.aprintf("%s: %s", lbl_prefix, raw, allocator = alloc)
		defer delete(lbl, alloc)
		return {}, format_arg_parse_err(lbl, raw_b, derr, alloc)
	}
	return doc, ""
}

@(private)
preload_shared_vars :: proc(sh: ^Shared_Query_State, o: ^Options, alloc: runtime.Allocator) -> string {
	sh.cli_vars = make([]stury.Session_Var, len(o.vars), alloc)
	sh.cli_var_owned = make([]bool, len(o.vars), alloc)
	for vs, i in o.vars {
		pv := stury.Session_Var{name = vs.name}
		switch vs.kind {
		case .Arg:
			pv.kind = .Text
			pv.text = vs.raw
		case .Arg_Json:
			pv.kind = .Document
			doc, err := build_json_arg(vs.raw, "invalid JSON text passed to --argjson", o.budget, alloc)
			if err != "" { return err }
			pv.doc, pv.has_doc = doc, true
		case .Raw_File, .Slurp_File:
			flag_s := "--rawfile" if vs.kind == .Raw_File else "--slurpfile"
			f_var, ferr_var := open_input_path(vs.raw, alloc)
			if ferr_var != nil {
				return fmt.aprintf("%s %s %s: Could not open %s: %s", flag_s, vs.name, vs.raw, vs.raw, format_os_error(ferr_var), allocator = alloc)
			}
			size_hint := 0
			if fi, serr := os.fstat(f_var, alloc); serr == nil {
				defer os.file_info_delete(fi, alloc)
				if fi.type == .Directory {
					os.close(f_var)
					return fmt.aprintf("%s %s %s: Could not read %s: Is a directory", flag_s, vs.name, vs.raw, vs.raw, allocator = alloc)
				}
				if fi.type == .Regular && fi.size > 0 && fi.size <= i64(max(int)) {
					size_hint = int(fi.size)
				}
			}
			exceeded := false
			data, rok_var := read_open_file_heap(f_var, vs.raw, size_hint, io.Writer{}, alloc, max_bytes = o.budget.memory, budget_exceeded = &exceeded)
			os.close(f_var)
			if !rok_var {
				if exceeded {
					return fmt.aprintf("%s %s %s: input exceeds memory limit (--max-memory)", flag_s, vs.name, vs.raw, allocator = alloc)
				}
				return fmt.aprintf("%s %s %s: Could not read %s", flag_s, vs.name, vs.raw, vs.raw, allocator = alloc)
			}
			pv.kind = .Text if vs.kind == .Raw_File else .Doc_List
			pv.text = string(data)
			sh.cli_var_owned[i] = true
			if vs.kind == .Slurp_File {
				bad_err: tape.Error
				bad_src: []u8
				docs, ok := collect_record_docs(data, engine.spec_of_id(.Json), .Concatenated, {budget = o.budget}, alloc, vs.raw, err_out = &bad_err, err_src_out = &bad_src)
				if !ok {
					sh.cli_vars[i] = pv
					lbl := fmt.aprintf("parse error in --slurpfile %s", vs.raw, allocator = alloc)
					defer delete(lbl, alloc)
					return format_arg_parse_err(lbl, bad_src, bad_err, alloc)
				}
				pv.doc_list = docs[:]
			}
		}
		sh.cli_vars[i] = pv
	}
	return ""
}

@(private)
preload_shared_pos :: proc(sh: ^Shared_Query_State, o: ^Options, alloc: runtime.Allocator) -> string {
	sh.cli_pos = make([]stury.Session_Pos, len(o.positional), alloc)
	for ps, i in o.positional {
		pp := stury.Session_Pos{text = ps.raw, is_doc = ps.is_json}
		if ps.is_json {
			doc, err := build_json_arg(ps.raw, "invalid JSON for --jsonargs", o.budget, alloc)
			if err != "" { return err }
			pp.doc, pp.has_doc = doc, true
		}
		sh.cli_pos[i] = pp
	}
	return ""
}

// Loads one named auxiliary source (from `--with` or SQL URI) into an `Input_View` + `engine.Aux_Source`.
@(private)
load_one_aux_source :: proc(
	o: ^Options,
	name, raw_path: string,
	has_fmt: bool,
	fmt_spec: engine.Spec,
	fmt_framing: engine.Framing,
	stdin_override: Maybe([]u8),
	allow_mmap: bool,
	stderr_w: io.Writer,
	read_alloc, alloc: runtime.Allocator,
) -> (v: Input_View, aux: engine.Aux_Source, exit_code: int) {
	sp := fmt_spec if has_fmt else engine.spec_of_id(.Json)
	fr := fmt_framing if has_fmt else engine.Framing.Single
	explicit_aux := has_fmt
	open_path, frag, has_frag := split_sheet_fragment_for_spec(raw_path, has_fmt, sp)
	if !explicit_aux {
		if dsp, ffr, ok := detect_path_format(open_path); ok {
			sp, fr = dsp, ffr
			explicit_aux = true
		} else if open_path == "-" && o.has_from {
			sp, fr = o.from_spec, o.from_framing
			explicit_aux = true
		}
	}
	sp = promote_yaml_spec(o, sp)
	w_entry, _ := engine.entry_of_spec(sp)
	rok: bool
	v, rok = read_input_view(open_path, stdin_override, stderr_w, read_alloc, allow_mmap = allow_mmap, max_memory = o.budget.memory, allow_compressed = true, is_binary = entry_skips_magic_decomp(w_entry), opts = o, spec_hint = sp if explicit_aux else nil)
	if !rok {
		return {}, {}, EXIT_RUNTIME if v.data_err else EXIT_USAGE
	}
	if !explicit_aux {
		sp, fr, _ = resolve_input_spec(o, open_path, v.data, alloc)
	}
	// Never leak the main input's sheet fragment or `--all-sheets`/`--header-row`
	// into aux sources; per-source `path#Sheet` fragments select only that aux source's sheet/range.
	aux_o := o^
	aux_o.sheet_in = sheet_opts_from_fragment(frag) if has_frag else {}
	aux = {name = name, file_path = "<stdin>" if open_path == "-" else raw_path, src = v.data, spec = sp, opts = read_opts_of(&aux_o, sp, nil, xml_transcoded = v.transcoded), framing = fr}
	return v, aux, EXIT_OK
}

@(private = "file")
Aux_Spec_Item :: struct {
	name:       string,
	path:       string,
	has_fmt:    bool,
	spec:       engine.Spec,
	framing:    engine.Framing,
	is_uri:     bool,
	uncapped:   bool,
	owned_path: bool,
}

@(private = "file")
destroy_aux_spec_items :: proc(items: ^[dynamic]Aux_Spec_Item, alloc: runtime.Allocator) {
	for it in items^ {
		if it.owned_path && len(it.path) > 0 { delete(it.path, alloc) }
	}
	delete(items^)
}

@(private = "file")
collect_aux_spec_items :: proc(
	o: ^Options,
	plan: ^query.Plan,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (items: [dynamic]Aux_Spec_Item, code: int) {
	items = make([dynamic]Aux_Spec_Item, 0, len(o.with_sources) + (len(plan.aux) if plan != nil else 0), alloc)
	for ws in o.with_sources {
		append(&items, Aux_Spec_Item{
			name    = ws.name,
			path    = ws.path,
			has_fmt = ws.has_fmt,
			spec    = ws.spec,
			framing = ws.framing,
		})
	}
	sq_script_dir := ""
	if o.sq && o.from_file {
		if ft, has_ft := o.filter.?; has_ft && ft != "" && ft != "-" {
			d := filepath.dir(ft)
			if d != "" && d != "." {
				sq_script_dir = d
			}
		}
	}
	if plan != nil {
		for pa in plan.aux {
			if (!pa.is_uri && pa.path == "") || pa.name == "" { continue }
			file_path := pa.path if pa.path != "" else pa.name
			dup := false
			for it in items {
				if it.name == pa.name { dup = true; break }
			}
			if dup { continue }
			if o.no_file_refs {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: query file reference '%s' disabled by --no-file-refs\n", file_path)
				}
				destroy_aux_spec_items(&items, alloc)
				return nil, EXIT_USAGE
			}
			eff_path := file_path
			owned_path := false
			base_dir := ""
			if o.sq && pa.source_file != "" && pa.source_file != "-" && pa.source_file != "<sq>" {
				d := filepath.dir(pa.source_file)
				if d != "" && d != "." {
					base_dir = d
				}
			} else if pa.source_file == "" && sq_script_dir != "" {
				base_dir = sq_script_dir
			}
			if base_dir != "" && file_path != "" && file_path != "-" && !filepath.is_abs(file_path) {
				if joined, jerr := filepath.join({base_dir, file_path}, alloc); jerr == nil {
					eff_path, owned_path = joined, true
				}
			}
			item := Aux_Spec_Item{name = pa.name, path = eff_path, is_uri = true, owned_path = owned_path}
			if pa.format_hint != "" {
				sp, fr, ok := parse_format(pa.format_hint)
				if !ok {
					if stderr_w.procedure != nil {
						msg := unknown_format_err(pa.format_hint, alloc)
						fmt.wprintf(stderr_w, "stury: error: source '%s': %s\n", pa.name, msg)
						delete(msg, alloc)
					}
					if owned_path { delete(eff_path, alloc) }
					destroy_aux_spec_items(&items, alloc)
					return nil, EXIT_USAGE
				}
				item.has_fmt, item.spec, item.framing = true, sp, fr
			}
			append(&items, item)
		}
	}
	return items, EXIT_OK
}

@(private = "file")
report_aux_load_err :: proc(
	lres: engine.Aux_Load_Result,
	items: []Aux_Spec_Item,
	sources: []engine.Aux_Source,
	stderr_w: io.Writer,
) -> int {
	fail_idx := 0
	for it, i in items {
		if it.name == lres.failed { fail_idx = i; break }
	}
	fit := items[fail_idx]
	fs := sources[fail_idx]
	disp := fs.file_path if fs.file_path != "" else fit.path
	if lres.read_err != nil {
		_ = print_tape_error(stderr_w, disp, lres.read_err, fs.src, fs.spec)
	} else if stderr_w.procedure != nil {
		if fit.is_uri {
			fmt.wprintf(stderr_w, "stury: error: failed to load source '%s'\n", fit.path)
		} else {
			fmt.wprintf(stderr_w, "stury: error: failed to load --with %s=%s\n", fit.name, fit.path)
		}
	}
	return EXIT_RUNTIME
}

@(private = "file")
load_aux_views_and_sources :: proc(
	o: ^Options,
	plan: ^query.Plan,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	read_alloc, alloc: runtime.Allocator,
	allow_mmap: bool,
	main_reads_stdin := false,
	reject_stdin_msg := "",
	bytes_out: ^u64 = nil,
) -> (items: [dynamic]Aux_Spec_Item, views: []Input_View, sources: []engine.Aux_Source, total_uncapped_bytes: int, code: int) {
	local_items, icode := collect_aux_spec_items(o, plan, stderr_w, alloc)
	if icode != EXIT_OK { return nil, nil, nil, 0, icode }
	n := len(local_items)
	if n == 0 { return local_items, nil, nil, 0, EXIT_OK }

	local_views := make([]Input_View, n, alloc)
	local_sources := make([]engine.Aux_Source, n, alloc)
	ok := false
	defer if !ok {
		for &v in local_views { input_view_release(&v) }
		delete(local_views, alloc)
		delete(local_sources, alloc)
		destroy_aux_spec_items(&local_items, alloc)
	}

	stdin_used := main_reads_stdin
	for &it, i in local_items {
		if it.path == "-" {
			if reject_stdin_msg != "" {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: --with %s=- %s\n", it.name, reject_stdin_msg)
				}
				return nil, nil, nil, 0, EXIT_USAGE
			}
			if stdin_used {
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: error: cannot read stdin '-' more than once across main input and --with sources")
				}
				return nil, nil, nil, 0, EXIT_USAGE
			}
			stdin_used = true
		}
		v, aux_src, acode := load_one_aux_source(o, it.name, it.path, it.has_fmt, it.spec, it.framing, stdin_override, allow_mmap, stderr_w, read_alloc, alloc)
		if acode != EXIT_OK { return nil, nil, nil, 0, acode }
		local_views[i] = v
		local_sources[i] = aux_src
		if bytes_out != nil { bytes_out^ += u64(len(v.data)) }
		if plan != nil {
			aux_named, has_named := query.aux_named_for(plan, it.name)
			it.uncapped = !(has_named && aux_named.has_max_records)
			if it.uncapped { total_uncapped_bytes += len(v.data) }
		}
	}
	ok = true
	return local_items, local_views, local_sources, total_uncapped_bytes, EXIT_OK
}

@(private)
load_shared_aux :: proc(
	sh: ^Shared_Query_State,
	o: ^Options,
	plan: ^query.Plan,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	stdin_override: Maybe([]u8) = nil,
	main_reads_stdin := false,
	base_runner: ^tape.Runner = nil,
	lazy_pool: ^host.Pool = nil,
	has_lazy_pool: ^bool = nil,
	parallel_min_bytes: int = 0,
) -> int {
	items, views, aux_list, total_uncapped_bytes, icode := load_aux_views_and_sources(
		o, plan, stdin_override, stderr_w, alloc, alloc,
		allow_mmap = true, main_reads_stdin = main_reads_stdin,
	)
	if icode != EXIT_OK { return icode }
	defer destroy_aux_spec_items(&items, alloc)
	defer delete(aux_list, alloc)
	if len(items) == 0 { return EXIT_OK }

	if o.threads != 1 && total_uncapped_bytes >= parallel_min_bytes {
		aux_runner := base_runner
		if aux_runner == nil && lazy_pool != nil && has_lazy_pool != nil {
			aux_runner = ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o)
		}
		if aux_runner != nil {
			for it, i in items {
				if it.uncapped { aux_list[i].opts.runner = aux_runner }
			}
		}
	}
	sh.aux_views = views
	aux_set, lres := engine.load_aux_sources(plan, aux_list, alloc)
	if lres.err != .None {
		return report_aux_load_err(lres, items[:], aux_list, stderr_w)
	}
	if o.with_attrs {
		for &b in aux_set.bindings {
			if b.doc.partial == nil && len(b.doc.nodes) > 0 && b.doc.format != nil && .Attribute in b.doc.format.facts {
				if aerr := engine.materialize_attrs(&b.doc, alloc); aerr != nil {
					engine.destroy_aux_set(&aux_set)
					if _, is_oom := aerr.(runtime.Allocator_Error); is_oom {
						fmt.wprintln(stderr_w, "stury: error: out of memory")
					} else {
						fmt.wprintln(stderr_w, "stury: error: invalid attribute text")
					}
					return EXIT_RUNTIME
				}
			}
		}
	}
	sh.aux_set, sh.has_aux = aux_set, true
	return EXIT_OK
}

@(private)
Cli_Loaded_Aux :: struct {
	views:   []Input_View,
	sources: []engine.Aux_Source,
	alloc:   runtime.Allocator,
}

@(private)
cli_aux_destroy :: proc(a: ^Cli_Loaded_Aux) {
	for &v in a.views { input_view_release(&v) }
	delete(a.views, a.alloc)
	delete(a.sources, a.alloc)
	a^ = {}
}

@(private)
cli_load_aux_sources :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	load_alloc, alloc: runtime.Allocator,
	reject_stdin_msg := "",
	bytes_out: ^u64 = nil,
) -> (aux: Cli_Loaded_Aux, code: int) {
	items, views, sources, _, icode := load_aux_views_and_sources(
		o, nil, stdin_override, stderr_w, load_alloc, alloc,
		allow_mmap = false, reject_stdin_msg = reject_stdin_msg, bytes_out = bytes_out,
	)
	if icode != EXIT_OK { return {}, icode }
	destroy_aux_spec_items(&items, alloc)
	return {views = views, sources = sources, alloc = alloc}, EXIT_OK
}
