package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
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
		if i < len(sh.cli_var_owned) && sh.cli_var_owned[i] { delete(pv.text, a) }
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
			raw_b := transmute([]u8)vs.raw
			doc, derr := engine.build(raw_b, engine.spec_of_id(.Json), {budget = o.budget}, alloc)
			if derr != nil {
				sh.cli_vars[i] = pv
				lbl := fmt.aprintf("invalid JSON text passed to --argjson: %s", vs.raw, allocator = alloc)
				defer delete(lbl, alloc)
				return format_arg_parse_err(lbl, raw_b, derr, alloc)
			}
			pv.doc, pv.has_doc = doc, true
		case .Raw_File, .Slurp_File:
			f_var, ferr_var := open_input_path(vs.raw, alloc)
			if ferr_var != nil {
				sh.cli_vars[i] = pv
				flag_s := "--rawfile" if vs.kind == .Raw_File else "--slurpfile"
				return fmt.aprintf("%s %s %s: Could not open %s: %s", flag_s, vs.name, vs.raw, vs.raw, format_os_error(ferr_var), allocator = alloc)
			}
			data, rok_var := read_open_file_heap(f_var, vs.raw, 0, io.Writer{}, alloc)
			os.close(f_var)
			if !rok_var {
				sh.cli_vars[i] = pv
				flag_s := "--rawfile" if vs.kind == .Raw_File else "--slurpfile"
				return fmt.aprintf("%s %s %s: Could not read %s", flag_s, vs.name, vs.raw, vs.raw, allocator = alloc)
			}
			pv.kind = .Text if vs.kind == .Raw_File else .Doc_List
			pv.text = string(data)
			sh.cli_var_owned[i] = true
			if vs.kind == .Slurp_File {
				docs := make([dynamic]tape.Document, alloc)
				it, ok := rec_loop_open(data, engine.spec_of_id(.Json), .Concatenated, {budget = o.budget}, false, vs.raw, io.Writer{}, alloc)
				bad_err: tape.Error = it.open_err if !ok else nil
				bad_src: []u8 = data
				if ok {
					for rec, _, rec_err in rec_loop_next(&it) {
						if rec_err != nil { bad_err, bad_src = rec_err, data; break }
						doc, berr := engine.build(rec, engine.spec_of_id(.Json), {budget = o.budget}, alloc)
						if berr != nil { bad_err, bad_src = berr, rec; break }
						append(&docs, doc)
					}
					if bad_err == nil && it.tail_err != nil { bad_err, bad_src = it.tail_err, data }
					rec_loop_close(&it)
				}
				if bad_err != nil {
					for &d in docs { tape.destroy_document(&d) }
					delete(docs)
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
			raw_b := transmute([]u8)ps.raw
			doc, derr := engine.build(raw_b, engine.spec_of_id(.Json), {budget = o.budget}, alloc)
			if derr != nil {
				sh.cli_pos[i] = pp
				lbl := fmt.aprintf("invalid JSON for --jsonargs: %s", ps.raw, allocator = alloc)
				defer delete(lbl, alloc)
				return format_arg_parse_err(lbl, raw_b, derr, alloc)
			}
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
			sp = o.from_spec
			explicit_aux = true
			if fe_in, ok_in := engine.entry_of_spec(sp); ok_in && (fe_in.tabular || .Columnar_Buffered_Write in fe_in.caps) {
				fr = fe_in.default_framing
			}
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
	// Never leak the main input's global `--sheet`/`--range`/`--table`/`--all-sheets`/`--header-row`
	// into aux sources; per-source `path#Sheet` fragments select only that aux source's sheet/range.
	aux_o := o^
	aux_o.sheet_in = sheet_opts_from_fragment(frag) if has_frag else {}
	aux = {name = name, src = v.data, spec = sp, opts = read_opts_of(&aux_o, sp, nil, xml_transcoded = v.transcoded), framing = fr}
	return v, aux, EXIT_OK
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
	Aux_Spec_Item :: struct {
		name:    string,
		path:    string,
		has_fmt: bool,
		spec:    engine.Spec,
		framing: engine.Framing,
		is_uri:  bool,
	}
	items := make([dynamic]Aux_Spec_Item, 0, len(o.with_sources) + (len(plan.aux) if plan != nil else 0), alloc)
	defer delete(items)

	for ws in o.with_sources {
		append(&items, Aux_Spec_Item{
			name    = ws.name,
			path    = ws.path,
			has_fmt = ws.has_fmt,
			spec    = ws.spec,
			framing = ws.framing,
		})
	}
	if plan != nil {
		for pa in plan.aux {
			if !pa.is_uri || pa.name == "" { continue }
			if o.no_file_refs {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: query file reference '%s' disabled by --no-file-refs\n", pa.name)
				}
				return EXIT_USAGE
			}
			dup := false
			for it in items {
				if it.name == pa.name { dup = true; break }
			}
			if !dup {
				append(&items, Aux_Spec_Item{name = pa.name, path = pa.name, is_uri = true})
			}
		}
	}
	n := len(items)
	if n == 0 { return EXIT_OK }

	views := make([]Input_View, n, alloc)
	aux_list := make([]engine.Aux_Source, n, alloc)
	defer delete(aux_list, alloc)

	total_uncapped_bytes := 0
	stdin_used := main_reads_stdin
	for it, i in items {
		if it.path == "-" {
			if stdin_used {
				for k in 0 ..< i { input_view_release(&views[k]) }
				delete(views, alloc)
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: error: cannot read stdin '-' more than once across main input and --with sources")
				}
				return EXIT_USAGE
			}
			stdin_used = true
		}
		v, aux_src, acode := load_one_aux_source(o, it.name, it.path, it.has_fmt, it.spec, it.framing, stdin_override, true, stderr_w, alloc, alloc)
		if acode != EXIT_OK {
			for k in 0 ..< i { input_view_release(&views[k]) }
			delete(views, alloc)
			return acode
		}
		views[i] = v
		aux_named, has_named := query.aux_named_for(plan, it.name)
		if !(has_named && aux_named.has_max_records) {
			total_uncapped_bytes += len(v.data)
		}
		aux_list[i] = aux_src
	}
	if o.threads != 1 && total_uncapped_bytes >= parallel_min_bytes {
		aux_runner := base_runner
		if aux_runner == nil && lazy_pool != nil && has_lazy_pool != nil {
			aux_runner = ensure_lazy_pool(base_runner, lazy_pool, has_lazy_pool, o)
		}
		if aux_runner != nil {
			for it, i in items {
				aux_named, has_named := query.aux_named_for(plan, it.name)
				if !(has_named && aux_named.has_max_records) {
					aux_list[i].opts.runner = aux_runner
				}
			}
		}
	}
	sh.aux_views = views
	aux_set, lres := engine.load_aux_sources(plan, aux_list, alloc)
	if lres.err != .None {
		fail_idx := 0
		for it, i in items {
			if it.name == lres.failed { fail_idx = i; break }
		}
		fit := items[fail_idx]
		if lres.read_err != nil {
			_ = print_tape_error(stderr_w, fit.path, lres.read_err, views[fail_idx].data, aux_list[fail_idx].spec)
		} else if stderr_w.procedure != nil {
			if fit.is_uri {
				fmt.wprintf(stderr_w, "stury: error: failed to load source '%s'\n", fit.path)
			} else {
				fmt.wprintf(stderr_w, "stury: error: failed to load --with %s=%s\n", fit.name, fit.path)
			}
		}
		return EXIT_RUNTIME
	}
	if o.with_attrs {
		for &b in aux_set.bindings {
			if b.doc.partial == nil && len(b.doc.nodes) > 0 && b.doc.format != nil && .Attribute in b.doc.format.facts {
				if aerr := engine.materialize_attrs(&b.doc, alloc); aerr != nil {
					engine.destroy_aux_set(&aux_set)
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME
				}
			}
		}
	}
	sh.aux_set, sh.has_aux = aux_set, true
	return EXIT_OK
}
