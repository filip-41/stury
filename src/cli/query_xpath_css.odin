package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// CLI execution for `--xpath` (+ `--xpath-ns`) and `--css` queries over XML/HTML documents.
// Shares the same `Render_Config`, `Out_Stream`, `--to` / `--root` / `--each` / `-c` / `-r` / `-e`
// rendering pipeline as jq, JSONPath, and SQL queries.

@(private = "file")
Xc_Emit_Ctx :: struct {
	o:              ^Options,
	cfg:            ^Render_Config,
	h:              ^query.Heap,
	osink:          ^Out_Stream,
	emit:           engine.Emitter,
	render_scratch: Render_Scratch,
	buf:            [dynamic]u8,
	label_sb:       strings.Builder,
	path_sb:        strings.Builder,
	path_scratch:   tape.Node_Path,
	file_name:      string,
	rec_place:      tape.Place,
	each_join:      string,
	tw:             ^engine.Dsv_Writer,
	tw_stage:       ^[dynamic]u8,
	rtw:            ^Render_Table_Writer,
	cw:             ^Columnar_Writer,
	emitted:        u64,
	last_falsy:     bool,
	nul_err:        bool,
	failed:         bool,
	stopped:        bool,
	err_msg:        string,
	target_facts:   tape.Facts,
	watch_facts:    tape.Facts,
	dropped:        tape.Facts,
	alloc:          runtime.Allocator,
}

@(private = "file")
xc_drop_writers :: proc(c: ^Xc_Emit_Ctx) {
	if c.tw != nil {
		engine.dsv_writer_drop(c.tw)
		free(c.tw, c.alloc)
		c.tw = nil
	}
	if c.tw_stage != nil {
		delete(c.tw_stage^)
		free(c.tw_stage, c.alloc)
		c.tw_stage = nil
	}
	if c.rtw != nil {
		render_table_writer_drop(c.rtw)
		free(c.rtw, c.alloc)
		c.rtw = nil
	}
	if c.cw != nil {
		columnar_writer_drop(c.cw)
		free(c.cw, c.alloc)
		c.cw = nil
	}
}

@(private = "file")
xc_finish_writers :: proc(c: ^Xc_Emit_Ctx, stderr_w: io.Writer, flush_render: bool) -> int {
	code := EXIT_OK
	if c.tw != nil {
		tw := c.tw
		stage := c.tw_stage
		c.tw, c.tw_stage = nil, nil
		_, err := engine.dsv_writer_end(tw)
		free(tw, c.alloc)
		defer if stage != nil {
			delete(stage^)
			free(stage, c.alloc)
		}
		if err != nil {
			if ioe, is_io := err.(io.Error); is_io {
				c.osink.failed, c.osink.io_err = true, ioe
				return report_stdout_error(stderr_w, ioe)
			}
			msg := write_error_string(err, c.alloc)
			fmt.wprintf(stderr_w, "stury: error: %s\n", msg)
			delete(msg, c.alloc)
			code = EXIT_RUNTIME
		} else if flush_render && stage != nil && len(stage^) > 0 {
			if !out_stream_bytes(c.osink, stage[:]) {
				return report_out_stream_error(c.osink, stderr_w)
			}
		}
	}
	if c.rtw != nil {
		rtw := c.rtw
		c.rtw = nil
		if flush_render {
			rerr, rmsg := render_table_writer_end(rtw)
			if rerr != nil {
				if ioe, is_io := rerr.(io.Error); is_io {
					if rmsg != "" { delete(rmsg, c.alloc) }
					c.osink.failed, c.osink.io_err = true, ioe
					free(rtw, c.alloc)
					return report_stdout_error(stderr_w, ioe)
				}
				msg := rmsg if rmsg != "" else write_error_string(rerr, c.alloc)
				fmt.wprintf(stderr_w, "stury: error: %s\n", msg)
				delete(msg, c.alloc)
				if code == EXIT_OK { code = EXIT_RUNTIME }
			}
		} else {
			render_table_writer_drop(rtw)
		}
		free(rtw, c.alloc)
	}
	if c.cw == nil && flush_render && c.cfg.to_columnar {
		cw, aerr := new(Columnar_Writer, c.alloc)
		if aerr == nil && cw != nil && columnar_writer_start(cw, c.cfg.to_spec, c.cfg.write_opts, int(c.o.budget.depth), out_stream_writer(c.osink), c.alloc) {
			c.cw = cw
		} else {
			if cw != nil { free(cw, c.alloc) }
			if code == EXIT_OK { code = EXIT_RUNTIME }
		}
	}
	if c.cw != nil {
		cw := c.cw
		c.cw = nil
		if flush_render {
			cerr, cmsg := columnar_writer_end(cw)
			if cerr != nil {
				if ioe, is_io := cerr.(io.Error); is_io {
					if cmsg != "" { delete(cmsg, c.alloc) }
					c.osink.failed, c.osink.io_err = true, ioe
					free(cw, c.alloc)
					return report_stdout_error(stderr_w, ioe)
				}
				msg := cmsg if cmsg != "" else write_error_string(cerr, c.alloc)
				fmt.wprintf(stderr_w, "stury: error: %s\n", msg)
				delete(msg, c.alloc)
				if code == EXIT_OK { code = EXIT_RUNTIME }
			}
		} else {
			columnar_writer_drop(cw)
		}
		free(cw, c.alloc)
	}
	return code
}

@(private = "file")
xc_emit_tabular_row :: proc(c: ^Xc_Emit_Ctx, row: query.Value) -> bool {
	if c.tw == nil {
		stage, serr := new([dynamic]u8, c.alloc)
		if serr != nil || stage == nil {
			c.failed, c.err_msg = true, strings.clone("out of memory", c.alloc)
			return false
		}
		stage.allocator = c.alloc
		tw, terr := new(engine.Dsv_Writer, c.alloc)
		if terr != nil || tw == nil {
			delete(stage^); free(stage, c.alloc)
			c.failed, c.err_msg = true, strings.clone("out of memory", c.alloc)
			return false
		}
		if engine.dsv_writer_start(tw, c.o.to_spec, {framing = .Lines, sort_keys = c.o.sort_keys, grow_header = c.o.grow_header, format = c.o.dsv_out}, dyn_bytes_writer(stage), c.alloc) != nil {
			free(tw, c.alloc)
			delete(stage^); free(stage, c.alloc)
			c.failed, c.err_msg = true, strings.clone("cannot start tabular writer", c.alloc)
			return false
		}
		c.tw, c.tw_stage = tw, stage
	}
	ok, werr := write_table_row(c.h, row, c.tw, &c.render_scratch)
	if !ok {
		err := werr if werr != nil else engine.Write_Error(engine.Write_Refused{why = .Not_A_Table})
		if ioe, is_io := err.(io.Error); is_io {
			c.osink.failed, c.osink.io_err, c.stopped = true, ioe, true
			return false
		}
		c.failed, c.err_msg = true, write_error_string(err, c.alloc)
		return false
	}
	if len(c.tw_stage^) > 0 {
		if !out_stream_bytes(c.osink, c.tw_stage[:]) {
			c.stopped = true
			return false
		}
		clear(c.tw_stage)
	}
	return true
}

@(private = "file")
xc_emit_value :: proc(raw: rawptr, v: query.Value) -> bool {
	c := (^Xc_Emit_Ctx)(raw)
	defer query.release(c.h, v)
	vt := query.type_of(v)
	c.emitted += 1
	c.last_falsy = (vt == .Null || vt == .False)

	cfg := c.cfg
	if cfg.to_tabular {
		if c.watch_facts != {} { c.dropped += value_dropped_facts(c.h, v, c.target_facts, c.o.diff_facts) }
		if vt == .Array {
			first, es := query.element(c.h, v, 0)
			if es != .Ok {
				c.failed, c.err_msg = true, strings.clone("tabular output failed", c.alloc)
				return false
			}
			ft := query.type_of(first)
			query.release(c.h, first)
			if ft == .Absent { return true }
			if ft == .Object || ft == .Array {
				cur, cs := query.cursor_open(c.h, v)
				if cs != .Ok {
					c.failed, c.err_msg = true, strings.clone("tabular output failed", c.alloc)
					return false
				}
				defer query.cursor_close(&cur)
				for {
					ek, elem, more, ens := query.cursor_next(c.h, &cur)
					if ens != .Ok {
						c.failed, c.err_msg = true, strings.clone("tabular output failed", c.alloc)
						return false
					}
					if !more { break }
					query.release(c.h, ek)
					ok := xc_emit_tabular_row(c, elem)
					query.release(c.h, elem)
					if !ok { return false }
				}
				return true
			}
		}
		return xc_emit_tabular_row(c, v)
	}
	if cfg.to_render != .None {
		if c.watch_facts != {} { c.dropped += value_dropped_facts(c.h, v, c.target_facts, c.o.diff_facts) }
		if c.rtw == nil {
			rtw, aerr := new(Render_Table_Writer, c.alloc)
			if aerr != nil || rtw == nil || !render_table_writer_start(rtw, cfg.to_render, c.o, out_stream_writer(c.osink), c.alloc) {
				if rtw != nil { free(rtw, c.alloc) }
				c.failed, c.err_msg = true, strings.clone("cannot start table renderer", c.alloc)
				return false
			}
			c.rtw = rtw
		}
		if !render_table_writer_value(c.rtw, c.h, v, &c.render_scratch) {
			err := c.rtw.err if c.rtw.err != nil else engine.Write_Error(engine.Write_Refused{why = .No_Spelling})
			c.failed, c.err_msg = true, write_error_string(err, c.alloc)
			return false
		}
		return true
	}
	if cfg.to_columnar {
		if c.watch_facts != {} { c.dropped += value_dropped_facts(c.h, v, c.target_facts, c.o.diff_facts) }
		if c.cw == nil {
			cw, aerr := new(Columnar_Writer, c.alloc)
			if aerr != nil || cw == nil || !columnar_writer_start(cw, cfg.to_spec, cfg.write_opts, int(c.o.budget.depth), out_stream_writer(c.osink), c.alloc) {
				if cw != nil { free(cw, c.alloc) }
				c.failed, c.err_msg = true, strings.clone("cannot start buffered writer", c.alloc)
				return false
			}
			c.cw = cw
		}
		if !columnar_writer_value(c.cw, c.h, v, &c.render_scratch) {
			err := c.cw.err if c.cw.err != nil else engine.Write_Error(engine.Write_Refused{why = .No_Spelling})
			c.failed, c.err_msg = true, write_error_string(err, c.alloc)
			return false
		}
		return true
	}
	if cfg.to_non_json {
		if cfg.one_doc && cfg.docs_emitted >= 1 {
			c.failed = true
			c.err_msg = fmt.aprintf("--to %s writes one document: the filter gave a second output; collect the outputs into one value or pass --root NAME", cfg.to_name, allocator = c.alloc)
			return false
		}
		e, _ := engine.entry_of_spec(cfg.to_spec)
		clear(&c.buf)
		val_dropped: tape.Facts
		ok, emsg := write_value_as_format(c.h, v, cfg.to_spec, cfg.write_opts, &c.buf, {}, int(c.o.budget.depth), c.alloc, no_doc_bypass = cfg.dedup_all, dropped_out = &val_dropped)
		if !ok {
			c.failed, c.err_msg = true, emsg
			return false
		}
		if val_dropped != {} && (c.o.diff_facts || vt == .Object || vt == .Array) { c.dropped += val_dropped }
		if e.family == .Yaml && cfg.docs_emitted >= 1 && !yaml_has_doc_start(c.buf[:]) {
			if !out_stream_bytes(c.osink, transmute([]u8)string("---\n")) {
				c.stopped = true
				return false
			}
		}
		if len(c.buf) > 0 && !out_stream_bytes(c.osink, c.buf[:]) {
			c.stopped = true
			return false
		}
		if !e.binary && (len(c.buf) == 0 || c.buf[len(c.buf) - 1] != '\n') {
			nl := [1]u8{'\n'}
			if !out_stream_write(c.osink, nl[:]) {
				c.stopped = true
				return false
			}
		}
		if cfg.one_doc || e.family == .Yaml { cfg.docs_emitted += 1 }
		return true
	}

	if c.o.path_out != .None && !c.o.where_mode {
		path_ok, perr := query.value_origin_path(c.h, v, &c.path_scratch)
		if perr != nil {
			c.failed, c.err_msg = true, strings.clone("out of memory", c.alloc)
			return false
		}
		format_path_out(&c.path_sb, c.o.path_out, &c.path_scratch, path_ok)
		clear(&c.buf)
		if c.each_join != "" {
			if cfg.color {
				append(&c.buf, "\e[35m")
				append(&c.buf, c.each_join)
				append(&c.buf, "\e[0m:")
			} else {
				append(&c.buf, c.each_join)
				append(&c.buf, ':')
			}
		}
		append(&c.buf, strings.to_string(c.path_sb))
		if cfg.raw0 {
			append(&c.buf, 0)
		} else if !cfg.join {
			append(&c.buf, '\n')
		}
		if !engine.emit_bytes(c.emit, c.buf[:]) {
			c.stopped = true
			return false
		}
		return true
	}

	prefix: []u8
	if c.o.where_mode || c.each_join != "" {
		strings.builder_reset(&c.label_sb)
		if c.each_join != "" {
			if cfg.color {
				strings.write_string(&c.label_sb, "\e[35m")
				strings.write_string(&c.label_sb, c.each_join)
				strings.write_string(&c.label_sb, "\e[0m:")
			} else {
				strings.write_string(&c.label_sb, c.each_join)
				strings.write_byte(&c.label_sb, ':')
			}
		}
		if c.o.where_mode {
			disp_file := "" if (c.o.each && c.o.no_filename) else c.file_name
			if pl, pok := query.value_place(c.h, v); pok {
				where_prefix(&c.label_sb, disp_file, pl)
			} else {
				where_computed_prefix(&c.label_sb, disp_file, c.rec_place, 0, false)
			}
			if c.o.path_out != .None {
				path_ok, perr := query.value_origin_path(c.h, v, &c.path_scratch)
				if perr != nil {
					c.failed, c.err_msg = true, strings.clone("out of memory", c.alloc)
					return false
				}
				format_path_out(&c.path_sb, c.o.path_out, &c.path_scratch, path_ok)
				strings.write_string(&c.label_sb, strings.to_string(c.path_sb))
				strings.write_byte(&c.label_sb, ' ')
			}
		}
		prefix = transmute([]u8)strings.to_string(c.label_sb)
	}
	if c.watch_facts != {} { c.dropped += value_dropped_facts(c.h, v, c.target_facts, c.o.diff_facts) }
	nf_err := ""
	st, stopped := render_value_to_emitter(c.h, v, cfg, prefix, &c.buf, c.emit, true, &c.nul_err, &c.render_scratch, &nf_err, c.alloc)
	if stopped {
		if nf_err != "" { delete(nf_err, c.alloc) }
		c.stopped = true
		return false
	}
	if st != .Ok {
		c.failed = true
		if nf_err != "" {
			c.err_msg = nf_err
		} else if c.nul_err {
			c.err_msg = strings.clone("Cannot dump a string containing NUL with --raw-output0 option", c.alloc)
		} else {
			c.err_msg = strings.clone("output rendering failed", c.alloc)
		}
		return false
	}
	return true
}

@(private = "file")
detect_markup_query_spec :: proc(o: ^Options, path: string, data: []u8, alloc: runtime.Allocator) -> engine.Spec {
	if o.has_from {
		return o.from_spec
	}
	if path != "-" {
		if e, _, ok := engine.format_of_path(path); ok {
			return e.spec
		}
	}
	if e, _, ok := engine.detect_format(data, alloc); ok {
		if e.family == .Html || e.family == .Xml {
			return e.spec
		}
		if o.xpath {
			return e.spec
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
) -> int {
	xp_prog: ^stury.Xpath_Program
	css_prov := engine.css_embed_provider()
	css_handle: rawptr

	if o.xpath {
		cfg.non_clamping_json = true
		ok: bool; ccode: int
		xp_prog, ok, ccode = compile_xpath_cmd(o, o.filter, stderr_w, alloc, stdin_override)
		if !ok { return ccode }
	} else {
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

	fb := [1]string{"-"}
	paths := o.files[:] if (len(o.files) > 0 || o.walked) else fb[:]
	has_cfg_rules := o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0
	show_labels := o.each && !o.no_filename && !o.where_mode

	emit := engine.Emitter{fn = out_sink_emit, data = osink}
	ectx := Xc_Emit_Ctx{
		o        = o,
		cfg      = cfg,
		osink    = osink,
		emit     = emit,
		buf      = make([dynamic]u8, 0, 256, alloc),
		label_sb = strings.builder_make(alloc),
		path_sb  = strings.builder_make(alloc),
		alloc    = alloc,
	}
	render_scratch_init(&ectx.render_scratch, alloc)
	defer if !fast_exit {
		xc_drop_writers(&ectx)
		render_scratch_destroy(&ectx.render_scratch)
		delete(ectx.buf)
		strings.builder_destroy(&ectx.label_sb)
		strings.builder_destroy(&ectx.path_sb)
		tape.destroy_node_path(&ectx.path_scratch)
		if ectx.err_msg != "" { delete(ectx.err_msg, alloc) }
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
		fp: File_Policy
		file_o := o^
		if has_cfg_rules {
			fp = resolve_file_policy(o, p, alloc)
			file_o = options_with_policy(o, &fp)
		}
		defer file_policy_destroy(&fp)
		disp := "<stdin>" if p == "-" else p
		hint_sp, _ := detect_file_spec(&file_o, p, alloc)
		hint_e, _ := engine.entry_of_spec(hint_sp)

		if show_labels && o.join {
			ectx.each_join = p
			osink.file_label, osink.open_line = "", false
		} else {
			ectx.each_join = ""
			osink.file_label, osink.open_line = p if show_labels else "", false
		}

		v, rok := read_input_view(p, stdin_override, stderr_w, alloc, max_memory = file_o.budget.memory, is_binary = entry_skips_magic_decomp(hint_e), opts = &file_o, spec_hint = hint_sp if (file_o.has_from || p != "-") else nil)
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

		sp := detect_markup_query_spec(&file_o, p, v.data, alloc)
		ro := read_opts_of(&file_o, sp, runner, xml_transcoded = v.transcoded)
		doc, berr := engine.build(v.data, sp, ro, alloc)
		if berr != nil {
			_ = print_tape_error(stderr_w, disp, berr, v.data, sp)
			has_exec_err = true
			if !o.each { break }
			continue
		}
		if file_o.xml_arrays == .Schema && file_o.schema_file != "" {
			if fe, ok := engine.entry_of_spec(sp); ok && .Xml_Arrays in fe.caps {
				if fsc, fsc_ok := schema_cache_get(&xml_sc_cache, &file_o, file_o.schema_file, stderr_w, stdin_override, strict_ddl_checks = false); fsc_ok {
					if nerr := engine.apply_xml_arrays(&doc, .Schema, fsc.description, alloc); nerr != nil {
						tape.destroy_document(&doc)
						_ = print_tape_error(stderr_w, disp, nerr, v.data, sp)
						has_exec_err = true
						if !o.each { break }
						continue
					}
				} else {
					tape.destroy_document(&doc)
					if !out_stream_flush(osink) {
						return report_out_stream_error(osink, stderr_w)
					}
					return EXIT_USAGE
				}
			}
		}

		h: query.Heap
		query.heap_init(&h, alloc, memory_limit = file_o.budget.memory, depth = int(file_o.budget.depth))
		doc_val, dst := query.document_value(&h, doc, owned = true)
		if dst != .Ok {
			tape.destroy_document(&doc)
			query.heap_destroy(&h)
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			has_exec_err = true
			break
		}
		d_block := (^query.Doc_Block)(doc_val.p)

		ectx.h = &h
		ectx.o = &file_o
		ectx.file_name = disp
		ectx.rec_place = tape.node_place(&d_block.doc, &d_block.index, tape.ROOT) if needs_provenance(&file_o) else {}
		ectx.emitted = 0
		ectx.failed = false
		ectx.stopped = false
		ectx.nul_err = false
		ectx.dropped = {}
		ectx.target_facts = target_facts_of(&file_o, cfg)
		ectx.watch_facts = watch_facts_for(&file_o, cfg, sp)
		if ectx.err_msg != "" {
			delete(ectx.err_msg, alloc)
			ectx.err_msg = ""
		}

		file_failed := false
		if o.xpath {
			qerr, emsg := stury.xpath_eval_doc(xp_prog, &h, &d_block.doc, d_block, xc_emit_value, &ectx, {
				namespaces = file_o.xpath_ns[:],
				budget     = file_o.budget,
			})
			if ectx.failed {
				fmt.wprintf(stderr_w, "stury: error (%s): %s\n", disp, ectx.err_msg)
				file_failed = true
				has_exec_err = true
			} else if qerr != .None && qerr != .Stopped {
				if qerr == .Exceeded {
					fmt.wprintf(stderr_w, "stury: budget exceeded (%s): resource limit exceeded%s\n", disp, budget_flag_hint(file_o.budget, ""))
				} else if emsg != "" {
					fmt.wprintf(stderr_w, "stury: xpath error (%s): %s\n", disp, emsg)
				} else {
					fmt.wprintf(stderr_w, "stury: xpath runtime error (%s)\n", disp)
				}
				file_failed = true
				has_exec_err = true
			}
		} else {
			steps := file_o.budget.steps
			steps_ptr := &steps if file_o.budget.steps > 0 else nil
			css_err := ""
			css_err_owned := false
			end := css_prov.run(css_prov.ctx, {
				handle          = css_handle,
				h               = &h,
				input           = doc_val,
				steps_remaining = steps_ptr,
				err_msg         = &css_err,
				err_msg_owned   = &css_err_owned,
			}, xc_emit_value, &ectx)
			defer if css_err_owned && css_err != "" { delete(css_err, alloc) }
			if ectx.failed {
				fmt.wprintf(stderr_w, "stury: error (%s): %s\n", disp, ectx.err_msg)
				file_failed = true
				has_exec_err = true
			} else if end != .Done && end != .Stopped {
				if end == .Exceeded {
					fmt.wprintf(stderr_w, "stury: budget exceeded (%s): resource limit exceeded%s\n", disp, budget_flag_hint(file_o.budget, ""))
				} else if css_err != "" {
					fmt.wprintf(stderr_w, "stury: css error (%s): %s\n", disp, css_err)
				} else {
					fmt.wprintf(stderr_w, "stury: css runtime error (%s)\n", disp)
				}
				file_failed = true
				has_exec_err = true
			}
		}

		total_emitted += ectx.emitted
		if ectx.emitted > 0 {
			last_falsy = ectx.last_falsy
		}

		query.release(&h, doc_val)
		query.heap_destroy(&h)
		ectx.h = nil

		if !file_failed && !ectx.failed && ectx.dropped != {} {
			maybe_write_dropped_facts(&file_o, nil, stderr_w, disp, ectx.dropped)
		}

		if o.each {
			if wcode := xc_finish_writers(&ectx, stderr_w, !ectx.failed && !file_failed); wcode != EXIT_OK {
				if osink.failed { return report_out_stream_error(osink, stderr_w) }
				has_exec_err = true
			}
			cfg.docs_emitted = 0
		}
		ectx.o = o
		if osink.failed {
			return report_out_stream_error(osink, stderr_w)
		}
		if has_exec_err && !o.each {
			break
		}
	}

	ectx.o = o
	if !o.each {
		if wcode := xc_finish_writers(&ectx, stderr_w, !has_open_err && !has_exec_err); wcode != EXIT_OK {
			if osink.failed { return report_out_stream_error(osink, stderr_w) }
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
