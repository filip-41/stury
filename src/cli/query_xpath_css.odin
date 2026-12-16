package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// CLI execution for `--xpath` (+ `--xpath-ns`) and `--css` queries over XML/HTML documents.
// Delegates value rendering, `--to` writers, `--where`/`--path-out`, and dropped-fact tracking
// directly to `cli_value_emit` and `finish_query_writers`.

@(private = "file")
Xc_Emit_Ctx :: struct {
	sh:              ^Shared_Query_State,
	w:               ^Query_Worker,
	emit:            engine.Emitter,
	meta:            engine.Record_Meta,
	emitted:         u64,
	last_falsy:      bool,
	failed:          bool,
	budget_exceeded: bool,
}

@(private = "file")
xc_emit_value :: proc(raw: rawptr, v: query.Value) -> bool {
	c := (^Xc_Emit_Ctx)(raw)
	defer query.release(&c.w.h, v)
	vt := query.type_of(v)
	c.emitted += 1
	c.last_falsy = (vt == .Null || vt == .False)
	ee := cli_value_emit(c.sh, c.w, v, c.meta, c.emit, "", true, false)
	if ee == .None { return true }
	if ee == .Stopped { return false }
	if eval_budget_exceeded(c.sh) || (ee == .No_Memory && c.sh.o.budget.memory > 0) {
		c.budget_exceeded = true
	} else {
		c.failed = true
		if c.w.err_msg == "" {
			c.w.err_msg = strings.clone("out of memory" if ee == .No_Memory else "output rendering failed", c.w.alloc)
		}
	}
	return false
}

@(private = "file")
detect_markup_query_spec :: proc(o: ^Options, hint_sp: engine.Spec, explicit_spec: bool, data: []u8, alloc: runtime.Allocator) -> engine.Spec {
	if explicit_spec {
		return hint_sp
	}
	if e, _, ok := engine.detect_format(data, alloc); ok {
		if e.family == .Html || e.family == .Xml || o.xpath {
			return promote_yaml_spec(o, e.spec)
		}
	}
	return engine.spec_of_id(.Html) if o.css else engine.spec_of_id(.Xml)
}

@(private)
run_xpath_css_query :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	osink: ^Out_Stream,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
	fast_exit: bool,
	rctx: ^Run_Ctx = nil,
) -> int {
	xp_prog: ^stury.Xpath_Program
	css_prov: query.Embed_Provider
	css_handle: rawptr

	if o.xpath {
		cfg.non_clamping_json = true
		ok: bool; ccode: int
		xp_prog, ok, ccode = compile_xpath_cmd(o, o.filter, stderr_w, alloc, stdin_override)
		if !ok { return ccode }
	} else {
		css_prov = engine.css_embed_provider()
		ok: bool; ccode: int
		css_handle, ok, ccode = compile_css_cmd(o, o.filter, stderr_w, alloc, stdin_override)
		if !ok { return ccode }
	}
	defer if !fast_exit {
		if xp_prog != nil { stury.xpath_destroy(xp_prog) }
		if css_handle != nil { css_prov.destroy(css_prov.ctx, css_handle, alloc) }
	}

	xml_sc_cache: Schema_Cache
	schema_cache_init(&xml_sc_cache, alloc)
	defer if !fast_exit { schema_cache_destroy(&xml_sc_cache) }

	paths := input_paths_or_stdin(o)
	show_labels := o.each && !o.no_filename && !o.where_mode

	sh: Shared_Query_State
	sh.o = o
	sh.cfg = cfg
	sh.osink = osink
	sh.stderr_w = stderr_w
	sh.rctx = rctx
	sh.session.lang = .Jsonpath
	sh.session.hooks.ctx = &sh
	sh.session.budget = o.budget
	to_e, to_ok := engine.entry_of_spec(o.to_spec)
	out_sc, sc_ok := load_columnar_out_schema(&xml_sc_cache, o, to_e, to_ok, stderr_w, stdin_override)
	if !sc_ok { return EXIT_USAGE }
	sh.out_schema = out_sc
	balloc := alloc
	if o.budget.memory > 0 {
		balloc = locked_allocator_of(&sh.budget_guard, alloc, o.budget.memory)
		sh.session.budget_alloc = balloc
		sh.session.budget_exceeded = &sh.budget_guard.exceeded
	}
	defer if !fast_exit { locked_allocator_destroy(&sh.budget_guard) }

	ex := Cli_Worker_Extra{where_sb = strings.builder_make(alloc)}
	if o.path_out != .None { ex.path_sb = strings.builder_make(alloc) }
	render_scratch_init(&ex.render_scratch, alloc)

	w := Query_Worker{
		session   = &sh.session,
		alloc     = alloc,
		buf       = make([dynamic]u8, 0, 256 if o.budget.memory == 0 else 0, balloc),
		user_data = &ex,
	}
	sh.session.serial_worker = &w
	defer if !fast_exit {
		drop_query_writers(&w, alloc)
		render_scratch_destroy(&ex.render_scratch)
		delete(w.buf)
		strings.builder_destroy(&ex.where_sb)
		strings.builder_destroy(&ex.path_sb)
		tape.destroy_node_path(&ex.path_scratch)
		for hname in ex.pipe_tab_header { delete(hname, alloc) }
		delete(ex.pipe_tab_header)
		if w.err_msg != "" { delete(w.err_msg, alloc) }
	}

	ectx := Xc_Emit_Ctx{
		sh   = &sh,
		w    = &w,
		emit = {fn = out_sink_emit, data = osink},
	}

	has_open_err := false
	has_exec_err := false
	total_emitted := u64(0)
	last_falsy := false

	for p in paths {
		if walk_report_unlisted(o, p, stderr_w) {
			has_open_err = true
			continue
		}
		fpc := file_policy_ctx_init(o, p, alloc)
		defer file_policy_ctx_destroy(&fpc)
		file_o := fpc.opts
		disp := "<stdin>" if p == "-" else p
		hint_sp, _, explicit_spec := detect_file_spec_info(&file_o, p, alloc)
		hint_e, _ := engine.entry_of_spec(hint_sp)

		if show_labels && o.join {
			sh.each_join_label = p
			osink.file_label, osink.open_line = "", false
		} else {
			sh.each_join_label = ""
			osink.file_label, osink.open_line = p if show_labels else "", false
		}

		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(hint_e), opts = &file_o, spec_hint = hint_sp if explicit_spec else nil)
		if !rok {
			if v.data_err {
				has_exec_err = true
				if !o.each { break }
			} else {
				has_open_err = true
			}
			continue
		}
		defer input_view_release(&v)
		out_stream_note_input(osink, u64(len(v.data)))

		sp := detect_markup_query_spec(&file_o, hint_sp, explicit_spec, v.data, alloc)
		fe, _ := engine.entry_of_spec(sp)
		if !check_xml_arrays_schema_binding(&file_o, sp, p, stderr_w) {
			if !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
			return EXIT_USAGE
		}
		file_xml_desc, xml_ok := resolve_file_xml_schema_desc(&file_o, o, fe.caps, nil, &xml_sc_cache, stdin_override, stderr_w)
		if !xml_ok {
			if !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
			return EXIT_USAGE
		}

		ro := read_opts_of(&file_o, sp, runner, xml_transcoded = v.transcoded)
		if o.budget.memory > 0 { ro.scratch = balloc }
		doc, berr := engine.build(v.data, sp, ro, balloc)
		if berr != nil {
			_ = print_tape_error(stderr_w, disp, berr, v.data, sp)
			has_exec_err = true
			if !o.each { break }
			continue
		}
		if nerr := engine.postprocess_xml_doc(&doc, file_o.xml_arrays, file_xml_desc, false, balloc); nerr != nil {
			tape.destroy_document(&doc)
			_ = print_tape_error(stderr_w, disp, nerr, v.data, sp)
			has_exec_err = true
			if !o.each { break }
			continue
		}

		query.heap_init(&w.h, alloc, memory_limit = file_o.budget.memory, depth = int(file_o.budget.depth), seed = tape.random_seed())
		doc_val, dst := query.document_value(&w.h, doc, owned = true)
		if dst != .Ok {
			tape.destroy_document(&doc)
			query.heap_destroy(&w.h)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			has_exec_err = true
			break
		}
		d_block := (^query.Doc_Block)(doc_val.p)

		sh.o = &file_o
		defer sh.o = o
		sh.session.budget = file_o.budget
		ex.file_name = disp
		ex.rec_place = tape.node_place(&d_block.doc, &d_block.index, tape.ROOT) if needs_provenance(&file_o) else {}
		ectx.meta = {file_path = disp}
		ectx.emitted, ectx.failed, ectx.budget_exceeded = 0, false, false
		w.nul_err = false
		if w.err_msg != "" { delete(w.err_msg, alloc); w.err_msg = "" }
		_ = take_dropped_facts(cfg)
		cfg.target_facts = target_facts_of(&file_o, cfg)
		cfg.watch_dropped_facts = watch_facts_for(&file_o, cfg, sp)

		lang_name := "xpath" if o.xpath else "css"
		eval_failed, eval_exceeded := false, false
		eval_err_msg := ""
		eval_err_owned := false
		if o.xpath {
			qerr, emsg := stury.xpath_eval_doc(xp_prog, &w.h, &d_block.doc, d_block, xc_emit_value, &ectx, {
				namespaces = file_o.xpath_ns[:],
				budget     = file_o.budget,
			})
			eval_exceeded = qerr == .Exceeded
			eval_failed = qerr != .None && qerr != .Stopped
			eval_err_msg = emsg
		} else {
			steps := file_o.budget.steps
			steps_ptr := &steps if file_o.budget.steps > 0 else nil
			end := css_prov.run(css_prov.ctx, {
				handle          = css_handle,
				h               = &w.h,
				input           = doc_val,
				steps_remaining = steps_ptr,
				err_msg         = &eval_err_msg,
				err_msg_owned   = &eval_err_owned,
			}, xc_emit_value, &ectx)
			eval_exceeded = end == .Exceeded
			eval_failed = end != .Done && end != .Stopped
		}
		defer if eval_err_owned && eval_err_msg != "" { delete(eval_err_msg, alloc) }

		file_failed := false
		if ectx.budget_exceeded {
			_ = print_tape_error(stderr_w, disp, tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
			file_failed = true
		} else if ectx.failed {
			fmt.wprintf(stderr_w, "stury: error (%s): %s\n", disp, w.err_msg)
			file_failed = true
		} else if eval_failed {
			if eval_exceeded {
				fmt.wprintf(stderr_w, "stury: budget exceeded (%s): resource limit exceeded%s\n", disp, budget_flag_hint(file_o.budget, ""))
			} else if eval_err_msg != "" {
				fmt.wprintf(stderr_w, "stury: %s error (%s): %s\n", lang_name, disp, eval_err_msg)
			} else {
				fmt.wprintf(stderr_w, "stury: %s runtime error (%s)\n", lang_name, disp)
			}
			file_failed = true
		}
		if file_failed {
			has_exec_err = true
			sync.atomic_store(&sh.had_any_err, 1)
		}

		total_emitted += ectx.emitted
		if ectx.emitted > 0 {
			last_falsy = ectx.last_falsy
		}

		query.release(&w.h, doc_val)
		query.heap_destroy(&w.h)

		if !file_failed {
			flush_dropped_facts(&file_o, cfg, stderr_w, disp)
		}

		if o.each {
			if file_failed { drop_tab_writer(&w) }
			if wcode := finish_query_writers(&w, osink, stderr_w, alloc, flush_render = !file_failed, flush_columnar = !cfg.to_columnar); wcode != EXIT_OK {
				if osink.failed { return report_out_stream_error(osink, stderr_w) }
				has_exec_err = true
			}
			cfg.docs_emitted = 0
		}
		if osink.failed {
			return report_out_stream_error(osink, stderr_w)
		}
		if has_exec_err && !o.each {
			break
		}
	}

	if !o.each || cfg.to_columnar {
		flush_end := !has_open_err && !has_exec_err
		if !flush_end { drop_tab_writer(&w) }
		if wcode := finish_query_writers(&w, osink, stderr_w, alloc, flush_render = flush_end, flush_columnar = true); wcode != EXIT_OK {
			if osink.failed || !out_stream_flush(osink) { return report_out_stream_error(osink, stderr_w) }
			if !has_open_err { return wcode }
			has_exec_err = true
		}
	}
	if !out_stream_flush(osink) {
		return report_out_stream_error(osink, stderr_w)
	}
	if has_open_err { return EXIT_USAGE }
	if has_exec_err { return EXIT_RUNTIME }
	if o.exit_status {
		if total_emitted == 0 { return EXIT_NO_OUTPUT }
		if last_falsy { return EXIT_FALSY }
	}
	return EXIT_OK
}
