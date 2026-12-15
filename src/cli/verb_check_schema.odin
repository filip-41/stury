package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"
import "stury:stury"

@(private, optimization_mode = "favor_size")
check_bytes_schema :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	display: string,
	src: []u8,
	sp: engine.Spec,
	rec_no: i64,
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	errs_shown: ^int = nil,
	max_errs_noted: ^bool = nil,
	include_file := false,
	ci_rep: ^CI_Report = nil,
	lidx: ^tape.Line_Index = nil,
	bl_filter: ^Baseline_Filter = nil,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	xml_transcoded := false,
	pre_doc: ^tape.Document = nil,
	pre_node := tape.ROOT,
) -> int {
	cap_ci_errs := o.max_errors if (ci_rep != nil && o.baseline_file == "" && o.update_baseline_file == "") else 0
	no_snip := len(o.redact_paths) > 0
	fail_walk :: proc(err: tape.Error, display: string, src: []u8, sp: engine.Spec, rec_no: i64, qw: ^Quarantine_Writer, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator, place_src: []u8, place_off: u64, ignoring: bool, ci_rep: ^CI_Report, lidx: ^tape.Line_Index, bl_filter: ^Baseline_Filter, cap_ci_errs: int, errs_shown: ^int, no_snippet: bool, line_offset: i64, col_offset: i64) -> int {
		if osink != nil { _ = out_stream_flush(osink) }
		if bl_filter != nil {
			return bl_filter_tape_error(bl_filter, stderr_w, display, err, src, sp, ignoring, place_src, place_off, alloc, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset)
		}
		_ = report_tape_error(ci_rep, stderr_w, display, err, src, sp, ignoring, place_src, place_off, lidx, cap_ci_errs, errs_shown, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset)
		if qw != nil && qw.active { _ = quarantine_write_bad(qw, rec_no, display, err, src, sp, alloc, place_src, place_off, line_offset = line_offset, col_offset = col_offset, lidx = lidx) }
		return EXIT_RUNTIME
	}

	sink: engine.Check_Sink
	engine.check_sink_init(&sink, alloc)
	defer engine.check_sink_destroy(&sink)

	psrc := place_src if len(place_src) > 0 else src
	e, _ := engine.entry_of_spec(sp)
	opt_fam := e.format.options if e.format != nil else .None
	is_xml := .Xml_Arrays in e.caps
	// A SQL DDL table checked as an array of rows (tabular input) also runs
	// the foreign-key pass below when it self-references: the main checker
	// judges rows alone, so only a built document can see the whole table.
	fk_self := stury.ddl_has_self_fk(sc.description)
	use_doc := (opt_fam == .Dsv && o.dsv_tolerate != {}) || (is_xml && (o.xml_tolerate != {} || o.xml_arrays != .Auto)) || (e.family == .Json && o.json_tolerate != {}) || (fk_self && schema_array_for_entry(o, e)) || e.family == .Sheet
	res: engine.Check_Result
	kept_doc: tape.Document
	has_kept_doc := false
	defer if has_kept_doc { tape.destroy_document(&kept_doc) }
	active_doc: ^tape.Document = pre_doc
	if pre_doc != nil {
		check_dups := tape.Duplicates.All if (is_xml && o.xml_arrays != .Auto && (o.dups == .Default || o.dups == .Group)) else o.dups
		res = engine.check_document_node(pre_doc, pre_node, &sc.plan, {dups = check_dups, best_match = true, skip_formats = o.no_formats, budget = o.budget, seed = tape.random_seed()}, &sink, alloc)
		if pre_node == tape.ROOT && fk_self && res.err.walk_err == nil && res.err.kind != .No_Memory && res.err.kind != .Exceeded {
			n_fk, fk_oom := stury.check_ddl_foreign_keys(pre_doc, sc.description, &sink, alloc)
			if n_fk > 0 { res.valid = false }
			if fk_oom {
				res.valid = false
				if res.err.kind == .None { res.err = {kind = .No_Memory} }
			}
		}
	} else if use_doc {
		doc, berr := engine.build(src, sp, read_opts_of(o, sp, nil, xml_transcoded = xml_transcoded), alloc)
		if berr != nil { return fail_walk(berr, display, src, sp, rec_no, qw, osink, stderr_w, alloc, place_src, place_off, o.skip_bad, ci_rep, lidx, bl_filter, cap_ci_errs, errs_shown, no_snip, line_offset, col_offset) }
		kept_doc = doc
		has_kept_doc = true
		active_doc = &kept_doc
		if e.family == .Sheet {
			maybe_warn_missing_cached_formulas(stderr_w, display, kept_doc.flags)
		}
		if is_xml && o.xml_arrays == .Schema {
			if nerr := engine.apply_xml_arrays(&kept_doc, .Schema, sc.description, alloc); nerr != nil {
				return fail_walk(nerr, display, src, sp, rec_no, qw, osink, stderr_w, alloc, place_src, place_off, o.skip_bad, ci_rep, lidx, bl_filter, cap_ci_errs, errs_shown, no_snip, line_offset, col_offset)
			}
		}
		check_dups := tape.Duplicates.All if (is_xml && o.xml_arrays != .Auto && (o.dups == .Default || o.dups == .Group)) else o.dups
		res = engine.check_document(&kept_doc, &sc.plan, {dups = check_dups, best_match = true, skip_formats = o.no_formats, budget = o.budget, seed = tape.random_seed()}, &sink, alloc)
		if fk_self && res.err.walk_err == nil && res.err.kind != .No_Memory && res.err.kind != .Exceeded {
			n_fk, fk_oom := stury.check_ddl_foreign_keys(&kept_doc, sc.description, &sink, alloc)
			if n_fk > 0 { res.valid = false }
			if fk_oom {
				res.valid = false
				if res.err.kind == .None { res.err = {kind = .No_Memory} }
			}
		}
	} else {
		dopts := o.dsv_in if (opt_fam == .Dsv && (o.dsv_in_set || o.infer)) else {}
		yopts := tape.Yaml_Options{dialect = o.yaml_schema} if (opt_fam == .Yaml && o.yaml_schema_set) else {}
		xopts := tape.Xml_Options{infer = o.infer, transcoded = xml_transcoded} if (opt_fam == .Xml && (o.infer || xml_transcoded)) else {}
		sopts := tape.Sheet_Options{sheet = o.sheet_in.sheet, no_header = o.dsv_in.no_header, all_sheets = o.sheet_in.all_sheets, header_row = o.sheet_in.header_row, flags = o.sheet_in.flags, selector = o.sheet_in.selector} if opt_fam == .Sheet else {}
		res = engine.check_schema(src, sp, &sc.plan, {dups = o.dups, best_match = true, skip_formats = o.no_formats, budget = o.budget, seed = tape.random_seed()}, &sink, alloc, dopts, yopts, xopts, sopts)
	}
	defer engine.check_result_destroy(&res)

	if res.err.walk_err != nil {
		return fail_walk(res.err.walk_err, display, src, sp, rec_no, qw, osink, stderr_w, alloc, place_src, place_off, o.skip_bad, ci_rep, lidx, bl_filter, cap_ci_errs, errs_shown, no_snip, line_offset, col_offset)
	}
	if res.err.kind != .None {
		err_val: tape.Error
		#partial switch res.err.kind {
		case .No_Memory:
			err_val = runtime.Allocator_Error.Out_Of_Memory
		case .Exceeded:
			ek := tape.Budget_Kind.Memory
			switch res.err.expected {
			case "steps":     ek = .Steps
			case "depth":     ek = .Depth
			case "nodes":     ek = .Nodes
			case "expansion": ek = .Expansion
			}
			err_val = tape.Exceeded{at = res.err.at, kind = ek}
		case .Bad_Option:
			err_val = tape.Bad_Option{res.err.keyword}
		}
		if err_val != nil {
			return fail_walk(err_val, display, src, sp, rec_no, qw, osink, stderr_w, alloc, place_src, place_off, o.skip_bad, ci_rep, lidx, bl_filter, cap_ci_errs, errs_shown, no_snip, line_offset, col_offset)
		}
	}
	if res.valid {
		if o.report == .Basic && ci_rep == nil && !write_basic_report_line(osink, sc, nil, {file = display if include_file else ""}, alloc) { return EXIT_USAGE }
		return EXIT_OK
	}

	if qw != nil && qw.active {
		if osink != nil { _ = out_stream_flush(osink) }
		if pre_doc != nil && pre_node != tape.ROOT {
			if row_json, _, werr := engine.write(pre_doc, engine.spec_of_id(.Json), {node = pre_node}, alloc); werr == nil {
				defer delete(row_json, alloc)
				_ = quarantine_write_invalid(qw, rec_no, display, sink.entries[:], row_json, engine.spec_of_id(.Json), {}, alloc, nil if e.binary else place_src, 0 if e.binary else place_off, o.redact_paths[:], line_offset = line_offset, col_offset = col_offset, lidx = lidx)
			}
		} else {
			_ = quarantine_write_invalid(qw, rec_no, display, sink.entries[:], src, sp, read_opts_of(o, sp, nil, xml_transcoded = xml_transcoded), alloc, place_src, place_off, o.redact_paths[:], line_offset = line_offset, col_offset = col_offset, lidx = lidx)
		}
	}

	cap_check_errors :: proc(list: []engine.Check_Error, max_errors: int, shown: ^int) -> ([]engine.Check_Error, bool) {
		if max_errors <= 0 { return list, false }
		already := shown^ if shown != nil else 0
		rem := max_errors - already
		out, trunc := list, false
		if rem <= 0 {
			out, trunc = nil, true
		} else if len(out) > rem {
			out, trunc = out[:rem], true
		}
		if shown != nil { shown^ += len(out) }
		return out, trunc
	}

	// `--baseline --report basic`: filter `Check_Error` entries by line-independent fingerprint
	// before applying `--max-errors` and delegating to `schema.write_basic_report`.
	if bl_filter != nil {
		me, owned_ptrs, me_ok := make_problem_entries(sink.entries[:], alloc)
		if !me_ok {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer free_problem_entries(me, owned_ptrs, alloc)

		norm_file, norm_err := ci_normalize_path(display, alloc, bl_filter.base_dir)
		if norm_err != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer delete(norm_file, alloc)
		kept, kerr := make([dynamic]engine.Check_Error, 0, len(sink.entries), alloc)
		if kerr != nil {
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
		defer delete(kept)
		for me_item, idx in me {
			ce := sink.entries[idx]
			code, _ := ci_schema_rule(me_item.kind, ce.keyword)
			dk, dk_err := ci_schema_detail_key(me_item.kind, ce.keyword, ce.expected, alloc)
			if dk_err != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return EXIT_RUNTIME
			}
			fp_buf: [64]u8
			inst_loc := ce.instance_location if ce.instance_location != "" else "/"
			fp := ci_compute_fingerprint({
				code        = code,
				file        = norm_file,
				pointer     = inst_loc,
				schema_path = ce.keyword_location,
				detail_key  = dk,
			}, &fp_buf)
			delete(dk, alloc)
			if !baseline_filter_take(bl_filter, fp) {
				if _, aerr := append(&kept, ce); aerr != nil {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
					return EXIT_RUNTIME
				}
			}
		}
		if len(kept) == 0 {
			if !write_basic_report_line(osink, sc, nil, {file = display if include_file else ""}, alloc) { return EXIT_USAGE }
			return EXIT_OK
		}
		b_entries, b_trunc := cap_check_errors(kept[:], o.max_errors, errs_shown)
		if !write_basic_report_line(osink, sc, b_entries, {file = display if include_file else "", truncated = b_trunc, invalid = true}, alloc) { return EXIT_USAGE }
		return EXIT_FALSY
	}

	unbounded_ci := ci_rep != nil && (o.baseline_file != "" || o.update_baseline_file != "")
	entries, truncated := cap_check_errors(sink.entries[:], 0 if unbounded_ci else o.max_errors, errs_shown)
	if ci_rep != nil {
		if truncated {
			ci_rep.truncated = true
			ci_rep.omitted_errors += len(sink.entries) - len(entries)
		}
		rs: Redact_Spans
		if ci_rep.keep_snippets && !e.binary && len(o.redact_paths) > 0 && len(psrc) > 0 && len(entries) > 0 {
			rs = redact_spans_collect(src, sp, read_opts_of(o, sp, nil, xml_transcoded = xml_transcoded), o.redact_paths[:], alloc)
		}
		defer redact_spans_destroy(&rs)
		if !ci_record_schema_errors(ci_rep, display, entries, psrc, place_off, e.binary, o.redact_paths[:], alloc, lidx, rec_no, &rs, line_offset = line_offset, col_offset = col_offset) {
			ci_rep.oom = true
			return EXIT_RUNTIME
		}
		return EXIT_FALSY
	}
	switch o.report {
	// .Ndjson reaches here only from diff drift; diagnostics print as lines to stderr.
	case .Lines, .Ndjson:
		if len(entries) > 0 {
			local_lidx: tape.Line_Index
			use_lidx := lidx
			if use_lidx == nil {
				local_lidx = tape.Line_Index{allocator = alloc}
				use_lidx = &local_lidx
			}
			defer if lidx == nil { tape.destroy_line_index(&local_lidx) }
			rs: Redact_Spans
			if !e.binary && len(o.redact_paths) > 0 && len(psrc) > 0 {
				rs = redact_spans_collect(src, sp, read_opts_of(o, sp, nil, xml_transcoded = xml_transcoded), o.redact_paths[:], alloc)
			}
			defer redact_spans_destroy(&rs)
			snip_buf: [1024]u8
			coord_sb: strings.Builder
			if e.family == .Sheet && active_doc != nil {
				strings.builder_init(&coord_sb, alloc)
			}
			defer if e.family == .Sheet && active_doc != nil { strings.builder_destroy(&coord_sb) }
			for ce, idx in entries {
				loc := ce.instance_location if ce.instance_location != "" else "/"
				redacted := len(o.redact_paths) > 0 && pointer_matches_redact(loc, o.redact_paths[:])
				msg: string
				if redacted {
					me, owned_ptrs, me_ok := make_problem_entries(entries[idx:idx + 1], alloc)
					if me_ok {
						msg = resolve_schema_error_msg(me[0], entries[idx:idx + 1], 0, o.redact_paths[:], alloc)
						free_problem_entries(me, owned_ptrs, alloc)
					} else {
						msg, _ = schema.error_message(ce, alloc)
					}
				} else {
					msg, _ = schema.error_message(ce, alloc)
				}
				if e.binary {
					if e.family == .Sheet && active_doc != nil {
						if coord, cok := resolve_schema_error_sheet_coord(active_doc, ce, &coord_sb, pre_node); cok {
							fmt.wprintf(stderr_w, "%s (%s): %s at %s\n", display, coord, msg, loc)
							delete(msg, alloc)
							continue
						}
					}
					fmt.wprintf(stderr_w, "%s: %s at %s\n", display, msg, loc)
					delete(msg, alloc)
					continue
				}
				off := min(place_off + ce.at, u64(len(psrc)))
				pl := tape.offset_place(psrc, use_lidx, off, 0, 1, alloc)
				disp_line := pl.line + u64(line_offset)
				disp_col := pl.col + (u64(col_offset) if pl.line == 1 else 0)
				if !redacted && !snippet_overlaps_redacted(&rs, psrc, place_off, off) && len(psrc) > 0 {
					if snip, has_snip := tape.error_snippet(snip_buf[:], psrc, off); has_snip {
						fmt.wprintf(stderr_w, "%s:%d:%d: %s at %s\n%s", display, disp_line, disp_col, msg, loc, snip)
						delete(msg, alloc)
						continue
					}
				}
				fmt.wprintf(stderr_w, "%s:%d:%d: %s at %s\n", display, disp_line, disp_col, msg, loc)
				delete(msg, alloc)
			}
		}
		if truncated && (max_errs_noted == nil || !max_errs_noted^) {
			if max_errs_noted != nil { max_errs_noted^ = true }
			fmt.wprintf(stderr_w, "%s: more failures past --max-errors %d\n", display, o.max_errors)
		}
	case .Basic:
		if !write_basic_report_line(osink, sc, entries, {file = display if include_file else "", truncated = truncated, invalid = true}, alloc) { return EXIT_USAGE }
	case .Problem:
		if len(entries) == 0 && truncated {
			return EXIT_FALSY
		}
		local_ci: CI_Report
		ci_report_init(&local_ci, alloc)
		defer ci_report_destroy(&local_ci)
		if !ci_record_schema_errors(&local_ci, display, entries, psrc, place_off, e.binary, o.redact_paths[:], alloc, lidx, rec_no, line_offset = line_offset, col_offset = col_offset) ||
		   !emit_problem_object(osink, display, local_ci.findings[:], truncated, false, alloc) {
			if osink.failed { return EXIT_USAGE }
			fmt.wprintln(stderr_w, "stury: error: out of memory")
			return EXIT_RUNTIME
		}
	case .Json, .Sarif, .Github, .Gitlab, .Junit:
	}
	return EXIT_FALSY
}

// Writes the Basic report of `entries` against `sc` as a line of JSON. A report that cannot be made writes nothing.
@(private, optimization_mode = "favor_size")
write_basic_report_line :: proc(osink: ^Out_Stream, sc: ^schema.Compiled, entries: []engine.Check_Error, ropts: schema.Report_Options, alloc: runtime.Allocator) -> bool {
	with_schema := ropts
	with_schema.schema = &sc.doc if sc.owns_doc else nil
	uri := "" if strings.has_prefix(sc.description.uri, "file://") else sc.description.uri
	doc, berr := schema.write_basic_report(entries, uri, sc.description.bases[:], with_schema, alloc)
	if berr.kind != .None {
		schema.error_destroy(&berr)
		return true
	}
	defer tape.destroy_document(&doc)
	return write_doc_line(osink, &doc, engine.spec_of_id(.Json), {}, alloc)
}

@(private = "file", optimization_mode = "favor_size")
resolve_schema_error_sheet_coord :: proc(doc: ^tape.Document, ce: engine.Check_Error, sb: ^strings.Builder, root_node := tape.ROOT) -> (string, bool) {
	if doc == nil || doc.ext == nil || len(doc.ext.sheet.meta) == 0 || len(doc.nodes) == 0 {
		return "", false
	}
	r := tape.Reader{doc = doc}
	cur := root_node
	for st in ce.path {
		nxt: tape.Node_Index
		p: tape.Presence
		#partial switch s in st {
		case tape.Name:
			nxt, p = tape.member(r, cur, string(s))
		case tape.Index:
			nxt, p = tape.element(r, cur, int(s))
		case:
			break
		}
		if p != .Found { break }
		cur = nxt
	}
	return doc_node_sheet_coord(doc, cur, sb)
}
