package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

// Formatting and format conversion (`stury fmt`).

@(private)
FMT_AMPLIFY_FACTOR :: u64(100)
@(private)
FMT_AMPLIFY_FLOOR  :: u64(64 * 1024 * 1024)

// Same-format YAML `fmt` must not silently drop these; refuse instead.
@(private)
FMT_YAML_DATA_FACTS :: tape.Facts{
	.Comment,
	.Comment_Inline,
	.Comment_Foot,
	.Tag,
	.Tag_Number,
	.Anchor,
	.Alias,
}

// Reports whether `src` is only a UTF-8 BOM, whitespace, and YAML `#` comments. Such a file has no document, so a
// formatter that writes nothing would erase it.
@(private = "file")
yaml_comment_only :: proc "contextless" (src: []u8) -> bool {
	i := 0
	if len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		i = 3
	}
	saw_comment := false
	for i < len(src) {
		switch src[i] {
		case ' ', '\t', '\n', '\r':
			i += 1
		case '#':
			saw_comment = true
			for i < len(src) && src[i] != '\n' && src[i] != '\r' {
				i += 1
			}
		case:
			return false
		}
	}
	// Empty/whitespace-only input has no comment to erase; let the normal path handle it.
	return saw_comment
}

@(private)
fmt_output_cap_bytes :: proc "contextless" (mem_budget, src_len: u64) -> (cap: u64) {
	amp := src_len * FMT_AMPLIFY_FACTOR if src_len <= max(u64) / FMT_AMPLIFY_FACTOR else max(u64)
	floor_cap := max(amp, FMT_AMPLIFY_FLOOR)
	if mem_budget > 0 && mem_budget < floor_cap {
		return mem_budget
	}
	return floor_cap
}

@(private = "file")
fmt_output_cap :: proc "contextless" (o: ^Options, src_len: u64) -> (cap: u64, from_max_mem: bool) {
	amp := src_len * FMT_AMPLIFY_FACTOR if src_len <= max(u64) / FMT_AMPLIFY_FACTOR else max(u64)
	floor_cap := max(amp, FMT_AMPLIFY_FLOOR)
	if o.budget.memory > 0 && o.budget.memory < floor_cap {
		return o.budget.memory, true
	}
	return floor_cap, false
}

@(private = "file")
doc_has_yaml_key_fact :: proc "contextless" (d: ^tape.Document) -> bool {
	for f in d.facts {
		if f.kind in (tape.Facts{.Tag, .Tag_Number, .Anchor, .Alias}) && uint(f.node) < uint(len(d.nodes)) && d.nodes[f.node].role == .Key {
			return true
		}
	}
	return false
}

@(private = "file")
apply_yaml_merge_preserve :: proc(o: ^Options, sp, to_sp: ^engine.Spec, e, to_e: ^engine.Format_Entry) -> bool {
	if e.family == .Yaml && to_e.family == .Yaml && o.to_render == .None &&
	   (e.id == .Yaml_Merge || (o.yaml_schema_set && o.yaml_schema == .Yaml_1_1)) {
		sp^ = engine.spec_of_id(.Yaml)
		e^, _ = engine.entry_of_spec(sp^)
		if !o.has_to || to_e.id == .Yaml_Merge {
			to_sp^ = sp^
			to_e^ = e^
		}
		return true
	}
	return false
}

@(private = "file")
fmt_write_fail :: proc(cap_w: ^Cap_Writer, stream_direct: bool, osink: ^Out_Stream, ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, cap_from_mem: bool) -> (code: int, changed: bool, io_err: bool) {
	if cap_w.exceeded {
		if stream_direct { _ = out_stream_flush(osink) }
		report_fmt_cap_exceeded(ci_rep, stderr_w, disp, cap_from_mem)
		return EXIT_RUNTIME, false, false
	}
	if stream_direct { return EXIT_USAGE, false, true }
	fmt.wprintln(stderr_w, "stury: error: out of memory")
	return EXIT_RUNTIME, false, false
}

@(private = "file")
report_fmt_safety_refusal :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, disp, detail_key, msg: string) {
	if ci_rep != nil {
		_ = ci_report_push(ci_rep, {
			code       = "fmt.refused",
			rule_name  = "Format refused",
			level      = .Error,
			file       = disp,
			detail_key = detail_key,
			message    = msg,
			exit_code  = EXIT_RUNTIME,
		})
	} else if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: error: %s: %s\n", disp, msg)
	}
}

@(private = "file")
report_fmt_cap_exceeded :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, from_max_mem: bool) {
	msg := "formatted output exceeds memory limit (--max-memory)" if from_max_mem else "formatted output exceeds amplification limit"
	if ci_rep != nil {
		_ = ci_report_push(ci_rep, {
			code       = "fmt.budget_exceeded",
			rule_name  = "Formatted output exceeded limit",
			level      = .Error,
			file       = disp,
			detail_key = "output_limit",
			message    = msg,
			exit_code  = EXIT_RUNTIME,
		})
	} else if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: budget exceeded (%s): %s\n", disp, msg)
	}
}

// `to_spec` is the *effective* write target (the source format for a same-format rewrite
// without `--to`, `o.to_spec` otherwise); callers that know it pass it explicitly so the
// value-only warning also fires on `stury fmt file.xlsx`. When `to_spec` is nil the effective
// target falls back to `o.to_spec` if `--to` was given.
@(private)
maybe_write_dropped_facts :: proc(o: ^Options, ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, dropped: tape.Facts, to_spec: engine.Spec = nil) {
	if dropped == {} { return }
	eff := dropped - {.Attribute} if o.with_attrs else dropped
	if eff == {} { return }
	eff_spec := to_spec
	if eff_spec == nil && o.has_to { eff_spec = o.to_spec }
	is_sheet_target := false
	if eff_spec != nil {
		if te, tok := engine.entry_of_spec(eff_spec); tok && te.family == .Sheet {
			is_sheet_target = true
		}
	}
	// Spreadsheet writes are value-only: formulas, merges, styles, hidden state, tables, defined names,
	// and auto-filters from a source workbook never reach the output. Warn loudly (even without `--facts`)
	// whenever a write to a spreadsheet target drops any of them.
	xl_subset := eff & {.Formula, .Merge, .Style, .Hidden, .Table, .Defined_Name, .Auto_Filter}
	if ci_rep != nil {
		if is_sheet_target && xl_subset != {} {
			label_buf: [128]u8
			labels := format_dropped_facts_labels(xl_subset, label_buf[:])
			msg_buf: [256]u8
			msg := fmt.bprintf(msg_buf[:], "spreadsheet output is value-only; dropped %s", labels)
			_ = ci_report_push(ci_rep, {
				code       = "fmt.value_only",
				rule_name  = "Spreadsheet output is value-only",
				level      = .Warning,
				file       = disp,
				detail_key = labels,
				message    = msg,
				exit_code  = EXIT_FALSY,
			})
		}
		return
	}
	if is_sheet_target && xl_subset != {} {
		write_sheet_value_only_warning(stderr_w, disp, xl_subset)
		eff -= xl_subset
		if eff == {} { return }
	}
	if o.facts {
		write_dropped_facts_note(stderr_w, disp, eff)
	} else if !o.raw && !o.join && !o.raw0 && .Attribute in eff {
		write_dropped_facts_note(stderr_w, disp, {.Attribute})
	}
}

@(private = "file")
format_dropped_facts_labels :: proc(dropped: tape.Facts, buf: []u8) -> string {
	Group :: struct {
		mask:  tape.Facts,
		label: string,
	}
	groups := [?]Group{
		{{.Comment, .Comment_Inline, .Comment_Foot}, "comments"},
		{{.Tag, .Tag_Number}, "tags"},
		{{.Anchor}, "anchors"},
		{{.Alias}, "aliases"},
		{{.Instruction, .Instruction_Foot}, "processing instructions"},
		{{.Doctype}, "doctype"},
		{{.Directive}, "directives"},
		{{.Attribute}, "attributes"},
		{{.Namespace}, "namespaces"},
		{{.Template_Syntax}, "template syntax"},
		{{.Name}, "names"},
		{{.Content}, "content"},
		{{.Formula}, "formulas"},
		{{.Merge}, "merges"},
		{{.Link}, "links"},
		{{.Style}, "styles"},
		{{.Hidden}, "hidden state"},
		{{.Table}, "tables"},
		{{.Defined_Name}, "defined names"},
		{{.Auto_Filter}, "auto-filters"},
		{{.Absent}, "missing fields"},
	}
	sb := strings.builder_from_bytes(buf)
	first := true
	for g in groups {
		if (dropped & g.mask) != {} {
			if !first { strings.write_string(&sb, ", ") }
			strings.write_string(&sb, g.label)
			first = false
		}
	}
	return strings.to_string(sb)
}

// Prints the loud value-only warning for spreadsheet targets that dropped workbook extras.
@(private)
write_sheet_value_only_warning :: proc(stderr_w: io.Writer, disp: string, dropped: tape.Facts) {
	if stderr_w.procedure == nil || dropped == {} { return }
	buf: [128]u8
	labels := format_dropped_facts_labels(dropped, buf[:])
	if labels == "" { return }
	fmt.wprintf(stderr_w, "stury: warning (%s): spreadsheet output is value-only; dropped %s\n", disp, labels)
}

// Prints a warning when a spreadsheet read encountered formula cells without cached values.
@(private)
maybe_warn_missing_cached_formulas :: proc(stderr_w: io.Writer, disp: string, flags: tape.Doc_Flags) {
	if stderr_w.procedure == nil || .Missing_Cached_Formulas not_in flags { return }
	fmt.wprintf(stderr_w, "stury: warning (%s): formula cells with no cached values were read as null (run stury inspect for details)\n", disp)
}

@(private = "file")
Zero_Indent_Writer :: struct {
	dst:           io.Writer,
	at_line_start: bool,
}

// Strips leading indentation spaces after every newline from strict JSON pretty output (`indent = 1`)
// to produce jq-compatible `--indent 0` formatting without a separate JSON tree walker.
@(private = "file")
zero_indent_writer :: proc(zw: ^Zero_Indent_Writer) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		z := (^Zero_Indent_Writer)(data)
		#partial switch mode {
		case .Query:
			return io.query_utility({.Write})
		case .Write:
			for rem := p; len(rem) > 0; {
				if z.at_line_start {
					i := 0
					for i < len(rem) && rem[i] == ' ' { i += 1 }
					rem = rem[i:]
					if len(rem) == 0 { break }
					z.at_line_start = false
				}
				nl := bytes.index_byte(rem, '\n')
				seg := rem[:nl + 1] if nl >= 0 else rem
				for left := seg; len(left) > 0; {
					wrote, err := io.write(z.dst, left)
					if err != .None { return 0, err }
					if wrote <= 0 { return 0, .Short_Write }
					left = left[wrote:]
				}
				if nl >= 0 { z.at_line_start = true }
				rem = rem[len(seg):]
			}
			return i64(len(p)), .None
		}
		return 0, .Empty
	}
	return {procedure = stream_proc, data = zw}
}

@(private = "file")
fmt_map_tape_budget_err :: proc(err: tape.Error, o: ^Options, bguard: ^Locked_Allocator) -> tape.Error {
	if bguard != nil && sync.atomic_load(&bguard.exceeded) != 0 {
		if _, is_ex := err.(tape.Exceeded); !is_ex {
			return tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}
		}
	}
	if o != nil && o.budget.memory > 0 {
		if _, is_a := err.(runtime.Allocator_Error); is_a {
			return tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}
		}
	}
	return err
}

@(private = "file")
fmt_map_budget_err :: proc(err: engine.Format_Error, o: ^Options, bguard: ^Locked_Allocator) -> engine.Format_Error {
	if bguard != nil && sync.atomic_load(&bguard.exceeded) != 0 {
		if te, is_t := err.(tape.Error); is_t {
			if _, is_ex := te.(tape.Exceeded); is_ex {
				return err
			}
		}
		return tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory})
	}
	if o != nil && o.budget.memory > 0 {
		if we, is_w := err.(engine.Write_Error); is_w {
			if _, is_a := we.(runtime.Allocator_Error); is_a {
				return tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory})
			}
		}
		if te, is_t := err.(tape.Error); is_t {
			if _, is_a := te.(runtime.Allocator_Error); is_a {
				return tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory})
			}
		}
	}
	return err
}

@(private = "file")
format_single_doc_to :: proc(
	dst_w: io.Writer,
	o: ^Options,
	sc: ^schema.Compiled,
	src: []u8,
	sp, to_sp: engine.Spec,
	ro: tape.Options,
	wopts: engine.Write_Options,
	alloc: runtime.Allocator,
	guard_yaml_key_fact := false,
	stderr_w: io.Writer = {},
	disp := "",
) -> (dropped: tape.Facts, yaml_key_fact: bool, err: engine.Format_Error) {
	e, _ := engine.entry_of_spec(sp)
	to_e, _ := engine.entry_of_spec(to_sp)
	need_xml_schema := .Xml_Arrays in e.caps && o.xml_arrays == .Schema && sc != nil
	need_with_attrs := o.with_attrs && e.format != nil && .Attribute in e.format.facts
	need_sheet_warn := e.family == .Sheet && stderr_w.procedure != nil
	need_schema_write := sc != nil && sc.description != nil && o.to_render == .None && (to_e.family == .Parquet || to_e.family == .Arrow)
	zw := Zero_Indent_Writer{dst = dst_w}
	eff_w, eff_wopts := dst_w, wopts
	if o.to_render == .None && !o.compact && o.indent_set && o.indent == 0 && !o.tab && to_e.id == .Json {
		eff_w = zero_indent_writer(&zw)
		eff_wopts.indent = 1
	}
	need_yaml_materialize := o.to_render == .None && e.tabular && to_e.family == .Yaml
	need_tabular_records := o.to_render == .None && (e.tabular || .Columnar_Buffered_Write in e.caps) && to_e.family == .Json && (o.to_framing == .Lines || o.to_framing == .Seq)
	need_dsv_grow := o.to_render == .None && to_e.tabular && eff_wopts.grow_header
	if need_tabular_records && e.tabular && to_e.id == .Json && o.to_framing == .Lines && !o.sort_keys && !o.ascii && !o.to_jcs {
		if handled, ferr := engine.format_dsv_ndjson_to(eff_w, src, sp, ro, alloc); handled {
			return {}, false, ferr
		}
	}
	if o.to_render != .None || need_xml_schema || need_with_attrs || need_yaml_materialize || need_tabular_records || need_dsv_grow || guard_yaml_key_fact || need_sheet_warn || need_schema_write {
		doc, berr := engine.build(src, sp, ro, alloc)
		if berr != nil { return {}, false, berr }
		defer tape.destroy_document(&doc)
		if need_sheet_warn {
			maybe_warn_missing_cached_formulas(stderr_w, disp, doc.flags)
		}
		if guard_yaml_key_fact && doc_has_yaml_key_fact(&doc) {
			return {}, true, nil
		}
		if need_xml_schema {
			if nerr := engine.apply_xml_arrays(&doc, .Schema, sc.description, alloc); nerr != nil {
				return {}, false, nerr
			}
		}
		if need_with_attrs {
			if aerr := engine.materialize_attrs(&doc, alloc); aerr != nil {
				return {}, false, aerr
			}
		}
		if o.to_render != .None {
			if werr := write_doc_render_to(dst_w, &doc, o.to_render, cli_render_opts(o), alloc); werr != nil {
				return {}, false, werr
			}
			return doc_fact_kinds(&doc), false, nil
		}
		if need_dsv_grow {
			one_doc := [1]tape.Document{doc}
			wtxt, wdr, werr := fmt_docs_to_tabular(one_doc[:], .Single, o, to_sp, eff_wopts, alloc)
			if werr != nil { return wdr, false, werr }
			defer delete(wtxt, alloc)
			if !write_all_to(eff_w, wtxt) { return wdr, false, engine.Write_Error(io.Error.Short_Write) }
			return wdr, false, nil
		}
		if need_yaml_materialize {
			tt: engine.Write_Token_Tape
			if terr := engine.token_tape_start(&tt, false, int(o.budget.depth), alloc); terr != nil {
				return {}, false, engine.Write_Error(terr)
			}
			defer engine.token_tape_drop(&tt)
			if terr := engine.tokens_of(&doc, tape.ROOT, &tt, engine.token_tape_take, alloc); terr != nil {
				return {}, false, terr
			}
			engine.token_tape_absorb_flags(&tt, doc.flags)
			mdoc, derr := engine.token_tape_document(&tt)
			if derr != nil { return {}, false, engine.Write_Error(derr) }
			wdr, werr := engine.write_to(eff_w, &mdoc, to_sp, eff_wopts, alloc)
			if werr != nil { return wdr, false, werr }
			return wdr, false, nil
		}
		if need_tabular_records {
			if len(doc.nodes) > 0 && doc.nodes[0].kind == .Array {
				row_wopts := eff_wopts
				row_wopts.indent = 0
				row_wopts.tab = false
				row_wopts.framing = .Seq if o.to_framing == .Seq else .Lines
				wdr, werr := engine.write_json_array_records_to(eff_w, &doc, to_sp, row_wopts, alloc)
				if werr != nil { return wdr, false, werr }
				return wdr, false, nil
			}
			wdr, werr := engine.write_to(eff_w, &doc, to_sp, eff_wopts, alloc, ro.runner, schema_desc = sc.description if need_schema_write else nil)
			if werr != nil { return wdr, false, werr }
			return wdr, false, nil
		}
		wdr, werr := engine.write_to(eff_w, &doc, to_sp, eff_wopts, alloc, ro.runner, schema_desc = sc.description if need_schema_write else nil)
		if werr != nil { return wdr, false, werr }
		return wdr, false, nil
	}
	dr, ferr := engine.format_to(eff_w, src, sp, to_sp, ro, eff_wopts, alloc)
	return dr, false, ferr
}

@(private)
doc_fact_kinds :: proc(doc: ^tape.Document) -> (kinds: tape.Facts) {
	for f in doc.facts {
		kinds += {f.kind}
	}
	return kinds
}

@(private)
write_dropped_facts_note :: proc(stderr_w: io.Writer, disp: string, dropped: tape.Facts) {
	if stderr_w.procedure == nil || dropped == {} { return }
	buf: [256]u8
	labels := format_dropped_facts_labels(dropped, buf[:])
	if labels == "" { return }
	fmt.wprintf(stderr_w, "stury: note (%s): dropped %s\n", disp, labels)
}

@(private = "file")
fmt_docs_to_tabular :: proc(
	docs: []tape.Document,
	fr: engine.Framing,
	o: ^Options,
	to_sp: engine.Spec,
	wopts: engine.Write_Options,
	alloc: runtime.Allocator,
) -> ([]u8, tape.Facts, engine.Write_Error) {
	buf: bytes.Buffer
	bytes.buffer_init_allocator(&buf, 0, 0 if o.budget.memory > 0 else 256, alloc)
	defer bytes.buffer_destroy(&buf)
	tw_opts := wopts
	tw_opts.framing = .Lines
	tw: engine.Dsv_Writer
	if serr := engine.dsv_writer_start(&tw, to_sp, tw_opts, bytes.buffer_to_stream(&buf), alloc); serr != nil {
		return nil, {}, serr
	}
	for &d in docs {
		unwrap_array := false
		if len(d.nodes) > 0 && d.nodes[0].kind == .Array {
			if fr == .Single {
				unwrap_array = true
			} else if len(docs) == 1 {
				r := tape.Reader{doc = &d}
				if first, p := tape.element(r, tape.ROOT, 0); p != .Found || d.nodes[first].kind == .Object || d.nodes[first].kind == .Array {
					unwrap_array = true
				}
			}
		}
		if unwrap_array {
			r := tape.Reader{doc = &d}
			it, _, cerr := tape.children(r, tape.ROOT, alloc)
			if cerr != nil {
				engine.dsv_writer_drop(&tw)
				return nil, {}, cerr
			}
			defer tape.destroy_children(&it)
			for {
				_, elem, p := tape.next_child(r, &it, .All)
				if p != .Found { break }
				if terr := engine.tokens_of(&d, elem, &tw, engine.dsv_writer_token, alloc); terr != nil {
					engine.dsv_writer_drop(&tw)
					return nil, {}, terr
				}
			}
		} else {
			if terr := engine.tokens_of(&d, tape.ROOT, &tw, engine.dsv_writer_token, alloc); terr != nil {
				engine.dsv_writer_drop(&tw)
				return nil, {}, terr
			}
		}
	}
	if _, eerr := engine.dsv_writer_end(&tw); eerr != nil {
		return nil, {}, eerr
	}
	dr: tape.Facts
	for &d in docs { dr += doc_fact_kinds(&d) }
	if o.dsv_out.comment != 0 { dr -= {.Comment} }
	cloned, cerr := slice.clone(bytes.buffer_to_bytes(&buf), alloc)
	if cerr != nil { return nil, dr, runtime.Allocator_Error.Out_Of_Memory }
	return cloned, dr, nil
}

@(private = "file")
fmt_check_records_schema :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	disp: string,
	src: []u8,
	sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report,
	no_snip: bool,
) -> int {
	rec_err_w := io.Writer{} if ci_rep != nil else stderr_w
	vit, vok := rec_loop_open(src, sp, fr, ro, false, disp, rec_err_w, alloc, no_snippet = no_snip)
	if !vok {
		if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, vit.open_err, src, sp, no_snippet = no_snip) }
		return EXIT_RUNTIME
	}
	defer rec_loop_close(&vit)
	vworst := EXIT_OK
	vrec_no := i64(0)
	errs_shown := 0
	max_errs_noted := false
	for rec, rinfo, err in rec_loop_next(&vit) {
		if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME }
		vrec_no += 1
		if err != nil {
			_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, no_snippet = no_snip)
			return EXIT_RUNTIME
		}
		rc := check_bytes_schema(o, sc, disp, rec, sp, vrec_no, nil, osink, stderr_w, alloc, src, rinfo.lo, &errs_shown, &max_errs_noted, ci_rep = ci_rep)
		if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME }
		vworst = max(vworst, rc)
	}
	if vit.tail_err != nil {
		if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, vit.tail_err, src, sp, no_snippet = no_snip) }
		return EXIT_RUNTIME
	}
	return vworst
}

@(private = "file")
fmt_check_post_schema :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	disp: string,
	formatted: []u8,
	to_sp: engine.Spec,
	fr: engine.Framing,
	ro: tape.Options,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report,
	xml_transcoded := false,
) -> int {
	post_o := o^
	post_ro := ro
	e, _ := engine.entry_of_spec(to_sp)
	if e.family == .Dsv || e.family == .Sheet {
		post_o.dsv_in = o.dsv_out if o.dsv_out_set else {}
		post_o.dsv_in.infer = o.dsv_in.infer || o.infer
		post_o.dsv_in_set = o.dsv_out_set
		post_ro = read_opts_of(&post_o, to_sp, ro.runner)
	} else if e.family == .Yaml && o.out_yaml_schema_set {
		post_o.yaml_schema, post_o.yaml_schema_set = o.out_yaml_schema, true
		post_ro = read_opts_of(&post_o, to_sp, ro.runner)
	}
	if !e.tabular && (fr == .Lines || fr == .Seq || fr == .Concatenated) {
		return fmt_check_records_schema(&post_o, sc, disp, formatted, to_sp, fr, post_ro, osink, stderr_w, alloc, ci_rep, len(post_o.redact_paths) > 0)
	}
	return check_bytes_schema(&post_o, sc, disp, formatted, to_sp, 1, nil, osink, stderr_w, alloc, ci_rep = ci_rep, xml_transcoded = xml_transcoded)
}

@(private = "file")
fmt_commit_output :: proc(
	o: ^Options,
	p, disp: string,
	orig, formatted: []u8,
	is_binary, diff_binary: bool,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc, diff_alloc: runtime.Allocator,
	changed: ^bool,
	ci_rep: ^CI_Report,
	iv: ^Input_View = nil,
	ip: In_Place_Target = {},
	sc: ^schema.Compiled = nil,
	out_sp: engine.Spec = nil,
	out_fr := engine.Framing.Single,
	ro: tape.Options = {},
	validate_schema := false,
) -> (code: int, open_err: bool, io_fatal: bool) {
	if o.in_place && validate_schema && sc != nil && out_sp != nil && !bytes.equal(formatted, orig) {
		xt := iv.transcoded if iv != nil else false
		if chk := fmt_check_post_schema(o, sc, disp, formatted, out_sp, out_fr, ro, osink, stderr_w, alloc, ci_rep, xml_transcoded = xt); chk != EXIT_OK {
			return chk, false, false
		}
	}
	if o.diff_preview && !write_unified_diff(osink, disp, orig, formatted, diff_binary, diff_alloc, o.budget.memory, color = o.color_mode == .Always) {
		if osink.failed { return EXIT_USAGE, false, true }
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return EXIT_RUNTIME, false, false
	}
	ccode := commit_file_output(o, p, disp, orig, formatted, "is not formatted", osink, stderr_w, alloc, changed, ci_rep, "fmt.unformatted", "File is not formatted", is_binary, iv = iv, ip = ip)
	return ccode, false, ccode == EXIT_USAGE && osink.failed
}

@(private = "file")
fmt_emit_record :: proc(
	dst_w: io.Writer,
	cap_w: ^Cap_Writer,
	stream_direct: bool,
	fb_buf: ^bytes.Buffer,
	o: ^Options,
	sc: ^schema.Compiled,
	disp: string,
	rec: []u8,
	place_src: []u8,
	place_off: u64,
	sp, to_sp: engine.Spec,
	to_e: engine.Format_Entry,
	eff_fr: engine.Framing,
	ro: tape.Options,
	wopts: engine.Write_Options,
	to_one_doc: bool,
	docs_written: ^int,
	rec_emitted: ^int,
	dropped: ^tape.Facts,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	cap_from_mem, no_snip: bool,
	alloc: runtime.Allocator,
	balloc: runtime.Allocator,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	guard_yaml_fmt := false,
	bguard: ^Locked_Allocator = nil,
) -> (code: int, ok: bool, io_fatal: bool) {
	if to_one_doc && docs_written^ >= 1 {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
		return EXIT_RUNTIME, false, false
	}
	shared_stdout := !o.check && !o.in_place && !o.diff_preview
	prefix: []u8
	if (o.to_framing == .Seq || (!o.has_to && eff_fr == .Seq)) && wopts.framing != .Seq {
		rs := [1]u8{0x1e}
		if !write_all_to(dst_w, rs[:]) {
			fc, _, fio := fmt_write_fail(cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
			return fc, false, fio
		}
	} else if to_e.family == .Yaml && ((shared_stdout && docs_written^ > 0) || rec_emitted^ > 0) && !yaml_has_doc_start(rec) {
		prefix = transmute([]u8)string("---\n")
	}
	if len(prefix) > 0 && !write_all_to(dst_w, prefix) {
		fc, _, fio := fmt_write_fail(cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
		return fc, false, fio
	}
	before_bytes := osink.total_written if stream_direct else u64(bytes.buffer_length(fb_buf))
	dr, key_fact, ferr := format_single_doc_to(dst_w, o, sc, rec, sp, to_sp, ro, wopts, balloc, guard_yaml_key_fact = guard_yaml_fmt)
	if key_fact {
		report_fmt_safety_refusal(ci_rep, stderr_w, disp, "yaml_key_fact", "YAML formatting would drop a key tag, anchor, or alias; refusing (use `edit` or an explicit conversion to drop it)")
		return EXIT_RUNTIME, false, false
	}
	if ferr != nil {
		if cap_w.exceeded {
			fc, _, fio := fmt_write_fail(cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
			return fc, false, fio
		}
		if stream_direct { _ = out_stream_flush(osink) }
		eff_ferr := fmt_map_budget_err(ferr, o, bguard)
		fcode := report_format_error(eff_ferr, disp, rec, sp, osink, stderr_w, alloc, place_src, place_off, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip, line_offset = line_offset, col_offset = col_offset)
		return fcode if stream_direct else EXIT_RUNTIME, false, stream_direct && fcode == EXIT_USAGE
	}
	dropped^ += dr
	after_bytes := osink.total_written if stream_direct else u64(bytes.buffer_length(fb_buf))
	last_b := osink.last_byte if stream_direct else (bytes.buffer_to_bytes(fb_buf)[bytes.buffer_length(fb_buf) - 1] if bytes.buffer_length(fb_buf) > 0 else 0)
	if !to_e.binary && !o.to_jcs && (after_bytes == before_bytes || last_b != '\n') {
		nl := [1]u8{'\n'}
		if !write_all_to(dst_w, nl[:]) {
			fc, _, fio := fmt_write_fail(cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
			return fc, false, fio
		}
	}
	if stream_direct && osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
	rec_emitted^ += 1
	docs_written^ += 1
	return EXIT_OK, true, false
}

@(private = "file")
Fmt_Rec_Action :: enum u8 { Emit, Skip, Fail }

@(private = "file", optimization_mode = "favor_size")
fmt_skip_bad_record :: proc(
	ci_rep: ^CI_Report, stderr_w: io.Writer, osink: ^Out_Stream, flush_osink: bool,
	disp: string, err: tape.Error, rec: []u8, sp: engine.Spec,
	qw: ^Quarantine_Writer, rec_no: i64, bad_cnt: ^int, alloc: runtime.Allocator,
	place_src: []u8, place_off: u64, no_snip: bool, line_offset: i64 = 0, use_place: bool = true,
) {
	if flush_osink { _ = out_stream_flush(osink) }
	if use_place {
		_ = report_tape_error(ci_rep, stderr_w, disp, err, rec, sp, ignoring = true, place_src = place_src, place_off = place_off, no_snippet = no_snip, line_offset = line_offset)
	} else {
		_ = report_tape_error(ci_rep, stderr_w, disp, err, place_src, sp, ignoring = true, no_snippet = no_snip, line_offset = line_offset)
	}
	if qw != nil && qw.active {
		_ = quarantine_write_bad(qw, rec_no, disp, err, rec, sp, alloc, place_src, place_off if use_place else 0, line_offset = line_offset)
	}
	if bad_cnt != nil { bad_cnt^ += 1 }
}

@(private = "file", optimization_mode = "favor_size")
fmt_prepare_framed_record :: proc(
	o: ^Options, sc: ^schema.Compiled, validate_schema: bool,
	disp: string, rec: []u8, place_off: u64, err: tape.Error,
	place_src: []u8, sp: engine.Spec, ro: tape.Options,
	rec_no: i64, qw: ^Quarantine_Writer, bad_cnt: ^int,
	osink: ^Out_Stream, stderr_w: io.Writer, ci_rep: ^CI_Report,
	errs_shown: ^int, max_errs_noted: ^bool,
	flush_osink, schema_always, validate_when_skip_bad, no_snip: bool,
	alloc: runtime.Allocator, line_offset: i64 = 0, schema_sp: engine.Spec = nil,
) -> (action: Fmt_Rec_Action, exit_code: int) {
	if err != nil {
		if o.skip_bad {
			fmt_skip_bad_record(ci_rep, stderr_w, osink, flush_osink, disp, err, rec, sp, qw, rec_no, bad_cnt, alloc, place_src, 0, no_snip, line_offset = line_offset, use_place = false)
			return .Skip, EXIT_OK
		}
		if flush_osink { _ = out_stream_flush(osink) }
		_ = report_tape_error(ci_rep, stderr_w, disp, err, place_src, sp, no_snippet = no_snip, line_offset = line_offset)
		return .Fail, EXIT_RUNTIME
	}
	if sc != nil && validate_schema && (o.skip_bad || schema_always) {
		chk_sp := schema_sp if schema_sp != nil else sp
		rc := check_bytes_schema(o, sc, disp, rec, chk_sp, rec_no, qw, osink, stderr_w, alloc, place_src, place_off, errs_shown, max_errs_noted, ci_rep = ci_rep, line_offset = line_offset)
		if rc != EXIT_OK || (ci_rep != nil && ci_rep.oom) {
			if o.skip_bad && (rc == EXIT_FALSY || rc == EXIT_RUNTIME) && (ci_rep == nil || !ci_rep.oom) {
				if bad_cnt != nil { bad_cnt^ += 1 }
				return .Skip, EXIT_OK
			}
			if flush_osink { _ = out_stream_flush(osink) }
			return .Fail, rc if rc != EXIT_OK else EXIT_RUNTIME
		}
	} else if validate_when_skip_bad && o.skip_bad {
		if verr := engine.validate(rec, sp, ro); verr != nil {
			fmt_skip_bad_record(ci_rep, stderr_w, osink, flush_osink, disp, verr, rec, sp, qw, rec_no, bad_cnt, alloc, place_src, place_off, no_snip, line_offset = line_offset)
			return .Skip, EXIT_OK
		}
	}
	return .Emit, EXIT_OK
}

@(private = "file")
fmt_stream_stdin :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	sp, to_sp: engine.Spec,
	to_e: engine.Format_Entry,
	fr: engine.Framing,
	is_pipe: bool,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	to_one_doc: bool,
	docs_written: ^int,
	alloc: runtime.Allocator,
	ci_rep: ^CI_Report,
	validate_schema: bool,
	qw: ^Quarantine_Writer = nil,
	bad_cnt: ^int = nil,
	diff_alloc: runtime.Allocator = {},
	bguard: ^Locked_Allocator = nil,
) -> (code: int, open_err: bool, io_fatal: bool) {
	disp := "<stdin>"
	bs, bok, data_err := open_stdin_byte_stream_ci(ci_rep, nil, o, sp, is_pipe, osink, stderr_w, alloc)
	if !bok {
		return EXIT_RUNTIME if data_err else EXIT_OK, !data_err, false
	}
	defer byte_stream_close(&bs)

	ro := read_opts_of(o, sp, runner, xml_transcoded = bs.transcoded)
	want_compact_default := !o.indent_set && (o.to_framing == .Lines || (!o.has_to && fr == .Lines))
	wopts := make_write_opts(o, to_sp, 0 if want_compact_default else o.indent)
	no_snip := len(o.redact_paths) > 0
	eff_fr := engine.Framing.Concatenated if fr == .Single else fr
	is_json_pipe := fr == .Single
	delim := u8(0x1e) if fr == .Seq else '\n'
	rec_err_w := io.Writer{} if ci_rep != nil else stderr_w

	out_cap, cap_from_mem := fmt_output_cap(o, 0)
	if is_json_pipe && !file_spec_is_explicit(o, "-", alloc) {
		_, _, was_probed, perr := byte_stream_probe_format(&bs, alloc)
		if perr != nil {
			_ = out_stream_flush(osink)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(perr))
			}
			return EXIT_USAGE, false, false
		}
		if was_probed {
			drained, dok, ddata := byte_stream_take_drained(&bs, disp, o.budget.memory, stderr_w, alloc)
			if !dok {
				return EXIT_RUNTIME if ddata else EXIT_USAGE, false, false
			}
			defer delete(drained, alloc)
			return fmt_one_file(o, sc, "-", drained, osink, stderr_w, runner, to_one_doc, docs_written, alloc, false, nil, ci_rep, diff_alloc, validate_schema, bguard = bguard)
		}
	}
	cap_w := Cap_Writer{dst = out_stream_writer(osink), limit = out_cap, armed = true}
	dst_w := cap_writer(&cap_w)
	dropped: tape.Facts
	rec_emitted := 0
	rec_no := i64(0)
	errs_shown := 0
	max_errs_noted := false
	bytes_read := u64(0)
	line_base := i64(1)
	lines_before := i64(0)
	col_before := i64(0)
	span_buf: [dynamic]u8
	if is_json_pipe { span_buf = make([dynamic]u8, 0, 1024, alloc) }
	defer delete(span_buf)

	if !is_json_pipe {
		seen_seq_rs := false
		for {
			batch, has := byte_stream_next_delim_batch(&bs, delim)
			if bs.budget_exceeded { _ = out_stream_flush(osink); return report_stream_budget_ci(ci_rep, nil, stderr_w, alloc), false, false }
			if bs.err != nil {
				_ = out_stream_flush(osink)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(bs.err))
				}
				return EXIT_USAGE, false, false
			}
			if !has { break }
			if fr == .Seq && !seq_check_leading_rs_chunk(batch, &seen_seq_rs) {
				_ = out_stream_flush(osink)
				return report_seq_missing_rs(stderr_w, disp), false, false
			}
			bytes_read += u64(len(batch))
			if !cap_from_mem { cap_w.limit, _ = fmt_output_cap(o, bytes_read) }

			it, ok := rec_loop_open(batch, sp, eff_fr, ro, o.skip_bad, disp, rec_err_w, alloc, no_snippet = no_snip, line_offset = line_base - 1, allow_bom = false)
			if !ok {
				_ = out_stream_flush(osink)
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, batch, sp, no_snippet = no_snip, line_offset = line_base - 1) }
				return EXIT_RUNTIME, false, false
			}
			for rec, rinfo, err in rec_loop_next(&it) {
				rec_no += 1
				act, arc := fmt_prepare_framed_record(o, sc, validate_schema, disp, rec, rinfo.lo, err, batch, sp, ro, rec_no, qw, bad_cnt, osink, stderr_w, ci_rep, &errs_shown, &max_errs_noted, flush_osink = true, schema_always = true, validate_when_skip_bad = true, no_snip = no_snip, alloc = alloc, line_offset = line_base - 1)
				if act == .Skip { continue }
				if act == .Fail { rec_loop_close(&it); return arc, false, false }
				if cap_from_mem && !to_one_doc { cap_w.written = 0 }
				ecode, eok, eio := fmt_emit_record(dst_w, &cap_w, true, nil, o, sc, disp, rec, batch, rinfo.lo, sp, to_sp, to_e, eff_fr, ro, wopts, to_one_doc, docs_written, &rec_emitted, &dropped, osink, stderr_w, ci_rep, cap_from_mem, no_snip, alloc, alloc, line_offset = line_base - 1, bguard = bguard)
				if !eok {
					rec_loop_close(&it)
					return ecode, false, eio
				}
			}
			tail_err := it.tail_err
			rec_loop_close(&it)
			if tail_err != nil {
				_ = out_stream_flush(osink)
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, tail_err, batch, sp, no_snippet = no_snip, line_offset = line_base - 1) }
				return EXIT_RUNTIME, false, false
			}
			line_base += count_newlines(batch)
			byte_stream_consume(&bs, len(batch))
		}
	} else {
		for {
			has, start_line, start_col, rerr := byte_stream_next_json_value(&bs, &span_buf, &lines_before, &col_before)
			if bs.budget_exceeded { _ = out_stream_flush(osink); return report_stream_budget_ci(ci_rep, nil, stderr_w, alloc), false, false }
			if rerr != nil {
				_ = out_stream_flush(osink)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(rerr))
				}
				return EXIT_USAGE, false, false
			}
			if !has { break }
			span := span_buf[:]
			if has_utf8_bom(span) {
				_ = out_stream_flush(osink)
				_ = report_tape_error(ci_rep, stderr_w, disp, tape.Fault{at = 0, kind = .Bad_Char}, span, sp, no_snippet = no_snip, line_offset = start_line, col_offset = start_col)
				return EXIT_RUNTIME, false, false
			}
			bytes_read += u64(len(span)) + 1
			if !cap_from_mem { cap_w.limit, _ = fmt_output_cap(o, bytes_read) }
			rec_no += 1
			if sc != nil && validate_schema {
				rc := check_bytes_schema(o, sc, disp, span, sp, rec_no, nil, osink, stderr_w, alloc, nil, 0, &errs_shown, &max_errs_noted, ci_rep = ci_rep, line_offset = start_line, col_offset = start_col)
				if rc != EXIT_OK || (ci_rep != nil && ci_rep.oom) {
					_ = out_stream_flush(osink)
					return rc if rc != EXIT_OK else EXIT_RUNTIME, false, false
				}
			}
			if cap_from_mem && !to_one_doc { cap_w.written = 0 }
			ecode, eok, eio := fmt_emit_record(dst_w, &cap_w, true, nil, o, sc, disp, span, nil, 0, sp, to_sp, to_e, eff_fr, ro, wopts, to_one_doc, docs_written, &rec_emitted, &dropped, osink, stderr_w, ci_rep, cap_from_mem, no_snip, alloc, alloc, line_offset = start_line, col_offset = start_col, bguard = bguard)
			if !eok { return ecode, false, eio }
		}
	}

	if rec_emitted == 0 && fr == .Single {
		if ci_rep != nil {
			_ = ci_record_empty_json(ci_rep, disp)
		} else {
			fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
		}
		return EXIT_RUNTIME, false, false
	}
	maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, dropped, to_sp)
	return EXIT_OK, false, false
}

@(private = "file")
COLUMNAR_CHUNK_ROWS :: 65536

// Visits every record in `src` (batched via `records_scan` for tabular inputs,
// per-record via `rec_loop_next` + `engine.build` otherwise). Pass 1 uses
// `report_errs = false` so any failure falls back silently to the buffered path;
// Pass 2 reports scan/build failures before returning.
@(private = "file")
fmt_walk_columnar_records :: proc(
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	iter_fr: engine.Framing,
	tabular: bool,
	disp: string,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	no_snip: bool,
	report_errs: bool,
	alloc: runtime.Allocator,
	ctx: rawptr,
	visit_doc: proc(ctx: rawptr, doc: ^tape.Document) -> bool,
	visit_docs: proc(ctx: rawptr, docs: []tape.Document) -> bool,
) -> bool {
	if tabular {
		open_ro := ro
		if e2, ok2 := engine.entry_of_spec(sp); ok2 && e2.format != nil && !tape.path_dups(e2.format, open_ro) {
			open_ro.dups = .Last
		}
		recs, rerr := engine.records_open(src, sp, .Lines, open_ro, nil, alloc)
		if rerr != nil {
			if report_errs { _ = report_tape_error(ci_rep, stderr_w, disp, rerr, src, sp, no_snippet = no_snip) }
			return false
		}
		defer tape.destroy_records(recs)
		whole_paths := [1][]tape.Step{{}}
		whole_grains := [1]tape.Grain{.Whole}
		dem, derr := tape.demand_of(whole_paths[:], whole_grains[:], nil, false, alloc)
		if derr != nil {
			if report_errs { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return false
		}
		defer tape.destroy_demand(&dem)
		out_recs: [256]tape.Record = ---
		docs: [256]tape.Document = ---
		for {
			n := tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, alloc)
			if n == 0 { break }
			for i in 0 ..< n {
				if out_recs[i].err != nil {
					if report_errs { _ = report_tape_error(ci_rep, stderr_w, disp, out_recs[i].err, src, sp, no_snippet = no_snip) }
					return false
				}
			}
			if !visit_docs(ctx, docs[:n]) {
				return false
			}
		}
		if recs.err != nil {
			if report_errs { _ = report_tape_error(ci_rep, stderr_w, disp, recs.err, src, sp, no_snippet = no_snip) }
			return false
		}
		return true
	}

	rec_err_w := stderr_w if (report_errs && ci_rep == nil) else io.Writer{}
	it, open_ok := rec_loop_open(src, sp, iter_fr, ro, false, disp, rec_err_w, alloc, no_snippet = no_snip)
	if !open_ok {
		if report_errs && ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, src, sp, no_snippet = no_snip) }
		return false
	}
	defer rec_loop_close(&it)
	for rec, rinfo, err in rec_loop_next(&it) {
		if err != nil {
			if report_errs { _ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, no_snippet = no_snip) }
			return false
		}
		d, berr := engine.build(rec, sp, ro, alloc)
		if berr != nil {
			tape.destroy_document(&d)
			if report_errs { _ = report_tape_error(ci_rep, stderr_w, disp, berr, rec, sp, false, src, rinfo.lo, no_snippet = no_snip) }
			return false
		}
		vok := visit_doc(ctx, &d)
		tape.destroy_document(&d)
		if !vok {
			return false
		}
	}
	if it.tail_err != nil {
		if report_errs && ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp, no_snippet = no_snip) }
		return false
	}
	return true
}

// Two-pass streaming columnar writer for Parquet/Arrow to a regular-file sink:
// Pass 1 prescans the whole input schema; `stream_writer_begin_preschema` starts
// immediately after Pass 1 (if refused, nothing reached the sink and we return
// `streamed = false` for the buffered path); Pass 2 flushes arena-backed chunks.
@(private = "file")
fmt_stream_columnar :: proc(
	o: ^Options,
	src: []u8,
	disp: string,
	sp, to_sp: engine.Spec,
	e, to_e: engine.Format_Entry,
	iter_fr: engine.Framing,
	ro: tape.Options,
	wopts: engine.Write_Options,
	out_cap: u64,
	cap_from_mem, no_snip: bool,
	to_one_doc: bool,
	docs_written: ^int,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	alloc: runtime.Allocator,
) -> (streamed: bool, code: int, io_fatal: bool) {
	if to_one_doc && docs_written^ >= 1 {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
		return true, EXIT_RUNTIME, false
	}

	ps: engine.Stream_Prescan
	if !engine.prescan_init(&ps, to_sp, alloc) {
		return false, EXIT_OK, false
	}
	ps_finished := false
	defer if !ps_finished { engine.prescan_destroy(&ps) }

	prescan_doc :: proc(ctx: rawptr, doc: ^tape.Document) -> bool {
		return engine.prescan_add((^engine.Stream_Prescan)(ctx), doc, tape.ROOT)
	}
	prescan_docs :: proc(ctx: rawptr, docs: []tape.Document) -> bool {
		return engine.prescan_add_docs((^engine.Stream_Prescan)(ctx), docs)
	}
	if !fmt_walk_columnar_records(src, sp, ro, iter_fr, e.tabular, disp, stderr_w, ci_rep, no_snip, false, alloc, &ps, prescan_doc, prescan_docs) {
		return false, EXIT_OK, false
	}
	preschema := engine.prescan_finish(&ps)
	ps_finished = true
	defer engine.preschema_destroy(&preschema)

	cap_w := Cap_Writer{dst = out_stream_writer(osink), limit = out_cap, armed = true}
	sw: engine.Stream_Writer
	defer engine.stream_writer_destroy(&sw)
	begun, berr := engine.stream_writer_begin_preschema(&sw, &preschema, cap_writer(&cap_w), wopts, alloc)
	if berr != nil {
		if cap_w.exceeded {
			report_fmt_cap_exceeded(ci_rep, stderr_w, disp, cap_from_mem)
			_ = out_stream_flush(osink)
			return true, EXIT_RUNTIME, false
		}
		fcode := report_format_error(berr, disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
		return true, fcode, fcode == EXIT_USAGE
	}
	if !begun {
		return false, EXIT_OK, false
	}

	Chunk_Ctx :: struct {
		sw:           ^engine.Stream_Writer,
		tokens:       engine.Write_Token_Tape,
		arena:        mem.Dynamic_Arena,
		chunk_rows:   u64,
		has_dates:    bool,
		target_facts: tape.Facts,
		dropped:      tape.Facts,
		max_depth:    int,
		err:          engine.Write_Error,
		alloc:        runtime.Allocator,
	}
	chunk_start :: proc(cc: ^Chunk_Ctx) -> bool {
		if terr := engine.token_tape_start(&cc.tokens, true, cc.max_depth, mem.dynamic_arena_allocator(&cc.arena)); terr != nil {
			cc.err = terr
			return false
		}
		cc.tokens.allow_nonfinite = true
		return true
	}
	chunk_flush :: proc(cc: ^Chunk_Ctx, restart: bool) -> bool {
		if cc.chunk_rows == 0 { return true }
		if !engine.token_tape_done(&cc.tokens) {
			cc.err = engine.Write_Refused{tape.Node_Index(cc.tokens.seq.taken), .Malformed}
			return false
		}
		doc, derr := engine.token_tape_document(&cc.tokens)
		if derr != nil {
			cc.err = derr
			return false
		}
		if cc.has_dates {
			doc.flags += {.Dates}
		}
		root := tape.Node_Index(1) if cc.chunk_rows == 1 else tape.ROOT
		if werr := engine.stream_writer_write_doc(cc.sw, &doc, root); werr != nil {
			cc.err = werr
			return false
		}
		engine.token_tape_drop(&cc.tokens)
		cc.tokens = {}
		mem.dynamic_arena_reset(&cc.arena)
		cc.chunk_rows = 0
		cc.has_dates = false
		return !restart || chunk_start(cc)
	}
	chunk_add_doc :: proc(ctx: rawptr, doc: ^tape.Document) -> bool {
		cc := (^Chunk_Ctx)(ctx)
		if terr := engine.tokens_of(doc, tape.ROOT, &cc.tokens, engine.token_tape_take, cc.alloc); terr != nil {
			cc.err = terr
			return false
		}
		cc.chunk_rows += 1
		cc.dropped |= doc.present - cc.target_facts
		if .Dates in doc.flags {
			cc.has_dates = true
		}
		if cc.chunk_rows >= COLUMNAR_CHUNK_ROWS {
			return chunk_flush(cc, true)
		}
		return true
	}
	chunk_add_docs :: proc(ctx: rawptr, docs: []tape.Document) -> bool {
		for &d in docs {
			if !chunk_add_doc(ctx, &d) { return false }
		}
		return true
	}

	c := Chunk_Ctx{
		sw           = &sw,
		target_facts = to_e.format.facts if to_e.format != nil else {},
		max_depth    = int(o.budget.depth),
		alloc        = alloc,
	}
	mem.dynamic_arena_init(&c.arena, alloc, alloc, block_size = 1 << 20)
	defer {
		engine.token_tape_drop(&c.tokens)
		mem.dynamic_arena_destroy(&c.arena)
	}
	if !chunk_start(&c) {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return true, EXIT_RUNTIME, false
	}

	walk_ok := fmt_walk_columnar_records(src, sp, ro, iter_fr, e.tabular, disp, stderr_w, ci_rep, no_snip, true, alloc, &c, chunk_add_doc, chunk_add_docs)
	if walk_ok && !chunk_flush(&c, false) {
		walk_ok = false
	}
	if walk_ok {
		if ferr := engine.stream_writer_finish(&sw); ferr != nil {
			c.err = ferr
			walk_ok = false
		}
	}
	if !walk_ok {
		fcode := EXIT_RUNTIME
		if cap_w.exceeded {
			report_fmt_cap_exceeded(ci_rep, stderr_w, disp, cap_from_mem)
		} else if c.err != nil {
			fcode = report_format_error(c.err, disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
		}
		if fcode != EXIT_USAGE { _ = out_stream_flush(osink) }
		return true, fcode, fcode == EXIT_USAGE
	}
	maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, c.dropped, to_sp)
	docs_written^ += 1
	if !out_stream_flush(osink) {
		return true, EXIT_USAGE, true
	}
	return true, EXIT_OK, false
}

@(private)
fmt_one_file :: proc(
	o: ^Options,
	sc: ^schema.Compiled,
	p: string,
	stdin_override: Maybe([]u8),
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	runner: ^tape.Runner,
	to_one_doc: bool,
	docs_written: ^int,
	alloc: runtime.Allocator,
	skip_release := false,
	changed: ^bool = nil,
	ci_rep: ^CI_Report = nil,
	diff_alloc: runtime.Allocator = {},
	validate_schema := true,
	out_is_yaml: ^bool = nil,
	qw: ^Quarantine_Writer = nil,
	bad_cnt: ^int = nil,
	ip_batch: ^In_Place_Batch = nil,
	ip_stage: ^In_Place_Stage = nil,
	bguard: ^Locked_Allocator = nil,
) -> (code: int, open_err: bool, io_fatal: bool) {
	if walk_report_unlisted(o, p, stderr_w) { return EXIT_OK, true, false }
	disp := "<stdin>" if p == "-" else p
	explicit_spec := file_spec_is_explicit(o, p, alloc)
	sp, fr := detect_file_spec(o, p, alloc)
	e, _ := engine.entry_of_spec(sp)
	to_sp := o.to_spec if o.has_to else sp
	to_e, _ := engine.entry_of_spec(to_sp)
	schema_in_sp, schema_out_sp := sp, to_sp
	preserve_yaml_merge := apply_yaml_merge_preserve(o, &sp, &to_sp, &e, &to_e)
	stream_direct := !o.check && !o.in_place && !o.diff_preview
	is_xml_root := o.to_render == .None && to_e.family == .Xml && o.xml_root != ""
	if !o.has_range && !o.to_jcs && p == "-" && stdin_override == nil && stream_direct && e.id == .Json &&
	   !(o.schema_table != "" && o.schema_file == "") &&
	   o.to_render == .None && !to_e.tabular && .Columnar_Buffered_Write not_in to_e.caps && !is_xml_root {
		is_pipe := !stdin_is_regular(alloc)
		if fr == .Lines || fr == .Seq || (fr == .Single && is_pipe) {
			return fmt_stream_stdin(o, sc, sp, to_sp, to_e, fr, is_pipe, osink, stderr_w, runner, to_one_doc, docs_written, alloc, ci_rep, validate_schema, qw, bad_cnt, diff_alloc, bguard)
		}
	}
	read_override := in_place_batch_staged_path(ip_batch, p, alloc) if (o.in_place && ip_batch != nil) else ""
	v, rok := read_input_view_ci(ci_rep, p, stdin_override, stderr_w, alloc, allow_mmap = !o.in_place, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(e), opts = o, spec_hint = sp if explicit_spec else nil, read_path_override = read_override)
	if !rok { return EXIT_RUNTIME if v.data_err else EXIT_OK, !v.data_err, false }
	defer if !skip_release { input_view_release(&v) }
	src := v.data
	if !explicit_spec && is_markdown_path(p) {
		report_fmt_safety_refusal(ci_rep, stderr_w, disp, "markdown", "Markdown is output-only; use `stury edit` for frontmatter")
		return EXIT_RUNTIME, false, false
	}
	if !explicit_spec {
		probed: bool
		sp, fr, probed = resolve_input_spec(o, p, src, alloc)
		if probed {
			e, _ = engine.entry_of_spec(sp)
			if !o.has_to {
				to_sp = sp
				to_e = e
			}
			schema_in_sp, schema_out_sp = sp, to_sp
			preserve_yaml_merge = apply_yaml_merge_preserve(o, &sp, &to_sp, &e, &to_e)
		}
	}
	if o.in_place && e.family == .Sheet {
		base_p, _ := engine.strip_compression_suffix(p)
		has_vba, has_extras := engine.sheet_lossy_extras(src, sp, alloc)
		if (len(base_p) >= 5 && strings.equal_fold(base_p[len(base_p) - 5:], ".xlsm")) || has_vba {
			report_fmt_safety_refusal(ci_rep, stderr_w, disp, "xlsm", "in-place fmt on macro-enabled .xlsm would strip VBA macros (vbaProject.bin); use `stury edit` or write to a new .xlsx without -i")
			return EXIT_RUNTIME, false, false
		}
		if to_e.family == .Sheet && o.to_render == .None && has_extras {
			report_fmt_safety_refusal(ci_rep, stderr_w, disp, "sheet_extras", "in-place fmt on this spreadsheet would strip workbook extras (tables, charts, drawings, pivots, media, links, or macros); use `stury edit -i` or write to a new file with `-o`")
			return EXIT_RUNTIME, false, false
		}
	}
	eff_o := o^
	if o.schema_table != "" && o.schema_file == "" && sc == nil {
		if e.family == .Sheet {
			if eff_o.sheet_in.sheet != "" && eff_o.sheet_in.selector != .Table {
				fmt.wprintln(stderr_w, "stury: --table cannot be combined with --sheet, --range, or --defined-name")
				return EXIT_USAGE, false, false
			}
			if eff_o.sheet_in.all_sheets {
				fmt.wprintln(stderr_w, "stury: --table and --all-sheets are mutually exclusive")
				return EXIT_USAGE, false, false
			}
			eff_o.sheet_in.sheet = o.schema_table
			eff_o.sheet_in.selector = .Table
			eff_o.schema_table = ""
		} else {
			fmt.wprintln(stderr_w, "stury: --table requires --schema <file> with a SQL DDL schema")
			return EXIT_USAGE, false, false
		}
	}
	if out_is_yaml != nil {
		out_is_yaml^ = to_e.family == .Yaml && eff_o.to_render == .None
	}
	ro := read_opts_of(&eff_o, sp, runner, xml_transcoded = v.transcoded)
	dalloc := diff_alloc if diff_alloc.procedure != nil else alloc
	if o.budget.memory > 0 { ro.scratch = dalloc }

	// Same-format YAML `fmt` refuses a rewrite that would drop document data. Comment-only files are
	// rejected upfront; key facts and dropped data facts are checked on the built document(s) while
	// output is buffered, so YAML is never parsed twice and nothing lossy reaches the sink.
	guard_yaml_fmt := e.family == .Yaml && to_e.family == .Yaml && eff_o.to_render == .None
	if guard_yaml_fmt && yaml_comment_only(src) {
		report_fmt_safety_refusal(ci_rep, stderr_w, disp, "yaml_comment_only", "YAML input contains only comments; refusing to erase it")
		return EXIT_RUNTIME, false, false
	}

	want_compact_default := !eff_o.indent_set && (eff_o.to_framing == .Lines || (!eff_o.has_to && fr == .Lines))
	wopts := make_write_opts(&eff_o, to_sp, 0 if want_compact_default else eff_o.indent)
	if preserve_yaml_merge {
		ro_y, _ := ro.format.(tape.Yaml_Options)
		ro_y.no_merge = true
		ro.format = ro_y
		w_y, _ := wopts.format.(tape.Yaml_Options)
		w_y.no_merge = true
		wopts.format = w_y
	}
	if e.family == .Sheet && to_e.family == .Sheet && eff_o.sheet_in.sheet == "" && !eff_o.sheet_in.all_sheets && eff_o.out_sheet == "" {
		fr = .Single
		so := eff_o.sheet_in
		so.no_header = eff_o.dsv_in.no_header
		so.all_sheets = true
		ro.format = so
	}

	no_snip := len(o.redact_paths) > 0
	if e.family == .Json && fr == .Single && is_empty_after_bom(src) {
		if ci_rep != nil {
			_ = ci_record_empty_json(ci_rep, disp)
		} else {
			fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
		}
		return EXIT_RUNTIME, false, false
	}

	out_cap, cap_from_mem := fmt_output_cap(o, u64(len(src)))
	if o.has_range {
		if sc != nil && validate_schema {
			if chk := check_bytes_schema(o, sc, disp, src, schema_in_sp, 1, nil, osink, stderr_w, alloc, ci_rep = ci_rep, xml_transcoded = v.transcoded); chk != EXIT_OK {
				return chk, false, false
			}
		}
		rng_out, rng_drop, rng_err, ferr := engine.format_range(src, sp, o.range_spec, ro, wopts, alloc)
		if rng_err != .None {
			msg: string
			ec := EXIT_RUNTIME
			switch rng_err {
			case .None:
			case .Invalid_Range:
				msg = fmt.aprintf("invalid --range %d:%d-%d:%d", o.range_spec.start_line, o.range_spec.start_col, o.range_spec.end_line, o.range_spec.end_col, allocator = alloc)
				ec = EXIT_USAGE
			case .Out_Of_Range:
				msg = fmt.aprintf("--range %d:%d-%d:%d is out of range", o.range_spec.start_line, o.range_spec.start_col, o.range_spec.end_line, o.range_spec.end_col, allocator = alloc)
			case .Unsupported_Format:
				msg = fmt.aprintf("--range is not supported for format %s", e.name, allocator = alloc)
				ec = EXIT_USAGE
			}
			defer delete(msg, alloc)
			if ci_rep != nil {
				_ = ci_report_push(ci_rep, {
					code       = "fmt.range",
					rule_name  = "Range format error",
					level      = .Error,
					file       = disp,
					detail_key = "range",
					message    = msg,
					exit_code  = ec,
				})
			} else if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error (%s): %s\n", disp, msg)
			}
			return ec, false, false
		}
		if ferr != nil {
			fcode := report_format_error(ferr, disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
			return fcode, false, fcode == EXIT_USAGE
		}
		defer delete(rng_out, alloc)
		if guard_yaml_fmt && rng_drop & FMT_YAML_DATA_FACTS != {} {
			report_fmt_safety_refusal(ci_rep, stderr_w, disp, "yaml_data_facts", "YAML formatting would drop comments, tags, anchors, or aliases; refusing (use `edit` or an explicit conversion to drop them)")
			return EXIT_RUNTIME, false, false
		}
		if u64(len(rng_out)) > out_cap {
			report_fmt_cap_exceeded(ci_rep, stderr_w, disp, cap_from_mem)
			return EXIT_RUNTIME, false, false
		}
		maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, rng_drop, to_sp)
		docs_written^ += 1
		if stream_direct {
			if !out_stream_bytes(osink, rng_out) {
				return EXIT_USAGE, false, true
			}
			if osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
			return EXIT_OK, false, false
		}
		return fmt_commit_output(o, p, disp, src, rng_out, false, false, osink, stderr_w, alloc, dalloc, changed, ci_rep, iv = &v, ip = {ip_batch, ip_stage}, sc = sc, out_sp = schema_out_sp, out_fr = .Single, ro = ro, validate_schema = validate_schema)
	}
	eff_fr := promote_single_framing(e, fr)
	if fr == .Single && eff_fr == .Concatenated && .Concat_Try_Single in e.caps && !o.skip_bad {
		if verr := engine.validate(src, sp, ro, alloc); verr == nil || !is_bad_char_fault(verr) {
			eff_fr = .Single
		}
	}

	rec_err_w := io.Writer{} if ci_rep != nil else stderr_w

	// Streaming Parquet eligibility (also widens tabular inputs into the
	// record loop below): direct output to a regular file, no schema check.
	// Auto-streaming is limited to tabular inputs (stable header schema)
	// whose effective duplicate policy is Last, matching records_scan.
	stream_dups_ok := false
	if e.format != nil {
		stream_dups_ok = tape.read_dups(e.format, o.dups) == .Last
	}
	// Streaming eligibility: the prescan below freezes a whole-input schema,
	// so widening/new columns match buffered inference for tabular and
	// NDJSON inputs alike. Tabular records_scan still needs Last-effective
	// dups (its dup-header resolution differs from whole-doc build).
	// `--compress` stays buffered (docs/cli.md): streaming through the
	// output compressor would leave a partial compressed file on failure.
	stream_parquet := stream_direct && o.to_render == .None && o.compress == .None && !to_e.tabular && (to_e.family == .Parquet || to_e.family == .Arrow) && (!e.tabular || stream_dups_ok) &&
		sc == nil && !o.skip_bad && out_stream_is_regular_file(osink, alloc)
	iter_fr := engine.Framing.Lines if (stream_parquet && e.tabular) else eff_fr

	if (!e.tabular || stream_parquet) && (iter_fr == .Lines || iter_fr == .Seq || iter_fr == .Concatenated) {
		if iter_fr == .Seq && !o.skip_bad && !seq_has_valid_leading_rs(src) {
			if stream_direct { _ = out_stream_flush(osink) }
			return report_seq_missing_rs(stderr_w, disp), false, false
		}
		// Validate all records against schema before writing anything (keeps `--in-place` untouched on failure).
		// Under `--skip-bad`, per-record schema validation happens inside the conversion loop below so valid records still pass through.
		if sc != nil && validate_schema && !o.skip_bad {
			if vworst := fmt_check_records_schema(o, sc, disp, src, schema_in_sp, iter_fr, ro, osink, stderr_w, alloc, ci_rep, no_snip); vworst != EXIT_OK {
				return vworst, false, false
			}
		}

		if stream_parquet {
			if streamed, scode, sio := fmt_stream_columnar(o, src, disp, sp, to_sp, e, to_e, iter_fr, ro, wopts, out_cap, cap_from_mem, no_snip, to_one_doc, docs_written, osink, stderr_w, ci_rep, dalloc); streamed {
				return scode, false, sio
			}
		}

		// A failed tabular `stream_parquet` prescan falls through to the single-document path below
		// so the CSV/TSV header stays intact (feeding headerless rows into `engine.build` would corrupt them).
		if !e.tabular {
		it, ok := rec_loop_open(src, sp, iter_fr, ro, o.skip_bad, disp, rec_err_w, alloc, no_snippet = no_snip)
		if !ok {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, src, sp, no_snippet = no_snip) }
			return EXIT_RUNTIME, false, false
		}
		defer rec_loop_close(&it)
		if o.to_render != .None || to_e.tabular || .Columnar_Buffered_Write in to_e.caps || is_xml_root {
			docs, derr := make([dynamic]tape.Document, dalloc)
			if derr != nil {
				_ = report_format_error(fmt_map_budget_err(tape.Error(derr), o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
				return EXIT_RUNTIME, false, false
			}
			defer {
				for &d in docs { tape.destroy_document(&d) }
				delete(docs)
			}
			rec_no := i64(0)
			errs_shown := 0
			max_errs_noted := false
			for rec, rinfo, err in rec_loop_next(&it) {
				rec_no += 1
				act, arc := fmt_prepare_framed_record(o, sc, validate_schema, disp, rec, rinfo.lo, err, src, sp, ro, rec_no, qw, bad_cnt, osink, stderr_w, ci_rep, &errs_shown, &max_errs_noted, flush_osink = false, schema_always = false, validate_when_skip_bad = false, no_snip = no_snip, alloc = alloc, schema_sp = schema_in_sp)
				if act == .Skip { continue }
				if act == .Fail { return arc, false, false }
				d, berr := engine.build(rec, sp, ro, dalloc)
				if berr != nil {
					eff_berr := fmt_map_tape_budget_err(berr, o, bguard)
					if o.skip_bad && (bguard == nil || sync.atomic_load(&bguard.exceeded) == 0) {
						fmt_skip_bad_record(ci_rep, stderr_w, osink, false, disp, eff_berr, rec, sp, qw, rec_no, bad_cnt, alloc, src, rinfo.lo, no_snip)
						continue
					}
					_ = report_tape_error(ci_rep, stderr_w, disp, eff_berr, rec, sp, false, src, rinfo.lo, no_snippet = no_snip)
					return EXIT_RUNTIME, false, false
				}
				if _, aerr := append(&docs, d); aerr != nil {
					tape.destroy_document(&d)
					_ = report_format_error(fmt_map_budget_err(tape.Error(aerr), o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
					return EXIT_RUNTIME, false, false
				}
			}
			if it.tail_err != nil {
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp, no_snippet = no_snip) }
				return EXIT_RUNTIME, false, false
			}
			if len(docs) == 0 && e.family == .Json && fr == .Single && eff_fr == .Concatenated && !o.skip_bad {
				if ci_rep != nil {
					_ = ci_record_empty_json(ci_rep, disp)
				} else {
					fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
				}
				return EXIT_RUNTIME, false, false
			}
			wtxt: []u8
			wdr: tape.Facts
			werr: engine.Write_Error
			if to_e.tabular {
				wtxt, wdr, werr = fmt_docs_to_tabular(docs[:], fr, o, to_sp, wopts, dalloc)
			} else if .Columnar_Buffered_Write in to_e.caps || is_xml_root {
				if to_one_doc && docs_written^ >= 1 {
					_ = out_stream_flush(osink)
					fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
					return EXIT_RUNTIME, false, false
				}
				tt: engine.Write_Token_Tape
				if terr := engine.token_tape_start(&tt, true, int(o.budget.depth), dalloc); terr != nil {
					werr = engine.Write_Error(terr)
				} else {
					defer engine.token_tape_drop(&tt)
					if to_e.family == .Parquet || to_e.family == .Arrow {
						tt.allow_nonfinite = true
					}
					for &d in docs {
						if terr := engine.tokens_of(&d, tape.ROOT, &tt, engine.token_tape_take, dalloc); terr != nil {
							werr = terr
							break
						}
						engine.token_tape_absorb_flags(&tt, d.flags)
					}
					if werr == nil {
						if !engine.token_tape_done(&tt) {
							werr = engine.Write_Refused{tape.Node_Index(tt.seq.taken), .Malformed}
						} else if tdoc, tderr := engine.token_tape_document(&tt); tderr != nil {
							werr = engine.Write_Error(tderr)
						} else {
							cwopts := wopts
							cwopts.node = tape.Node_Index(1) if len(docs) == 1 else tape.ROOT
							col_sc_desc: ^engine.Schema_Description = sc.description if (sc != nil && (to_e.family == .Parquet || to_e.family == .Arrow)) else nil
							wtxt, wdr, werr = engine.write(&tdoc, to_sp, cwopts, dalloc, runner, schema_desc = col_sc_desc)
							if werr != nil {
								fcode := report_format_error(fmt_map_budget_err(werr, o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip, ref_doc = &tdoc, ref_root = cwopts.node)
								return fcode, false, fcode == EXIT_USAGE
							}
							if is_xml_root && (len(wtxt) == 0 || wtxt[len(wtxt) - 1] != '\n') {
								with_nl, aerr := make([]u8, len(wtxt) + 1, dalloc)
								if aerr != nil {
									delete(wtxt, dalloc)
									wtxt, werr = nil, runtime.Allocator_Error.Out_Of_Memory
								} else {
									copy(with_nl, wtxt)
									with_nl[len(wtxt)] = '\n'
									delete(wtxt, dalloc)
									wtxt = with_nl
								}
							}
						}
					}
				}
				if werr == nil { docs_written^ += 1 }
			} else if len(docs) == 1 {
				wdr = doc_fact_kinds(&docs[0])
				wtxt, werr = write_doc_render(&docs[0], o.to_render, cli_render_opts(o), dalloc)
			} else {
				for &d in docs { wdr += doc_fact_kinds(&d) }
				ropts := cli_render_opts(o)
				if o.to_render == .Table {
					wtxt, werr = engine.write_table_docs(docs[:], ropts, dalloc)
				} else {
					wtxt, werr = engine.write_markdown_docs(docs[:], ropts, dalloc)
				}
			}
			if werr != nil {
				fcode := report_format_error(fmt_map_budget_err(werr, o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
				return fcode, false, fcode == EXIT_USAGE
			}
			defer delete(wtxt, dalloc)
			if u64(len(wtxt)) > out_cap {
				report_fmt_cap_exceeded(ci_rep, stderr_w, disp, cap_from_mem)
				return EXIT_RUNTIME, false, false
			}
			maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, wdr, to_sp)
			maybe_write_inferred_facts_note(o, ci_rep, stderr_w, disp, sp)
			return fmt_commit_output(o, p, disp, src, wtxt, to_e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep, iv = &v, ip = {ip_batch, ip_stage}, sc = sc, out_sp = schema_out_sp, out_fr = iter_fr, ro = ro, validate_schema = validate_schema)
		}

		// Stream directly to stdout when not `--check`/`--in-place`/`--diff`, so partial output flushes before a later parse error.
		// Same-format YAML `fmt` buffers its output so a lossy rewrite can be refused before anything reaches the sink.
		if guard_yaml_fmt {
			stream_direct = false
		}
		fb_buf: bytes.Buffer
		if !stream_direct { bytes.buffer_init_allocator(&fb_buf, 0, 0 if o.budget.memory > 0 else len(src), dalloc) }
		defer if !stream_direct { bytes.buffer_destroy(&fb_buf) }
		raw_dst_w := out_stream_writer(osink) if stream_direct else bytes.buffer_to_stream(&fb_buf)
		cap_w := Cap_Writer{dst = raw_dst_w, limit = out_cap, armed = true}
		dst_w := cap_writer(&cap_w)
		dropped: tape.Facts
		rec_emitted := 0
		rec_no := i64(0)
		errs_shown := 0
		max_errs_noted := false
		for rec, rinfo, err in rec_loop_next(&it) {
			rec_no += 1
			act, arc := fmt_prepare_framed_record(o, sc, validate_schema, disp, rec, rinfo.lo, err, src, sp, ro, rec_no, qw, bad_cnt, osink, stderr_w, ci_rep, &errs_shown, &max_errs_noted, flush_osink = stream_direct, schema_always = false, validate_when_skip_bad = true, no_snip = no_snip, alloc = alloc, schema_sp = schema_in_sp)
			if act == .Skip { continue }
			if act == .Fail { return arc, false, false }
			ecode, eok, eio := fmt_emit_record(dst_w, &cap_w, stream_direct, &fb_buf, o, sc, disp, rec, src, rinfo.lo, sp, to_sp, to_e, eff_fr, ro, wopts, to_one_doc, docs_written, &rec_emitted, &dropped, osink, stderr_w, ci_rep, cap_from_mem, no_snip, alloc, dalloc, guard_yaml_fmt = guard_yaml_fmt, bguard = bguard)
			if !eok { return ecode, false, eio }
		}
		if it.tail_err != nil {
			if stream_direct { _ = out_stream_flush(osink) }
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp, no_snippet = no_snip) }
			return EXIT_RUNTIME, false, false
		}
		if rec_emitted == 0 && e.family == .Json && fr == .Single && eff_fr == .Concatenated && !o.skip_bad {
			if ci_rep != nil {
				_ = ci_record_empty_json(ci_rep, disp)
			} else {
				fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
			}
			return EXIT_RUNTIME, false, false
		}
		if guard_yaml_fmt && dropped & FMT_YAML_DATA_FACTS != {} {
			report_fmt_safety_refusal(ci_rep, stderr_w, disp, "yaml_data_facts", "YAML formatting would drop comments, tags, anchors, or aliases; refusing (use `edit` or an explicit conversion to drop them)")
			return EXIT_RUNTIME, false, false
		}
		maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, dropped, to_sp)
		maybe_write_inferred_facts_note(o, ci_rep, stderr_w, disp, sp)
		if stream_direct { return EXIT_OK, false, false }
		return fmt_commit_output(o, p, disp, src, bytes.buffer_to_bytes(&fb_buf), to_e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep, iv = &v, ip = {ip_batch, ip_stage}, sc = sc, out_sp = schema_out_sp, out_fr = iter_fr, ro = ro, validate_schema = validate_schema)
		}
	}

	if sc != nil && validate_schema {
		if chk := check_bytes_schema(o, sc, disp, src, schema_in_sp, 1, nil, osink, stderr_w, alloc, ci_rep = ci_rep, xml_transcoded = v.transcoded); chk != EXIT_OK {
			return chk, false, false
		}
	}
	if to_one_doc && docs_written^ >= 1 {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", o.to_name)
		return EXIT_RUNTIME, false, false
	}

	// Same-format YAML `fmt` buffers its output so a lossy rewrite can be refused before anything reaches the sink.
	if guard_yaml_fmt {
		stream_direct = false
	}
	buf: bytes.Buffer
	if !stream_direct { bytes.buffer_init_allocator(&buf, 0, 0 if o.budget.memory > 0 else len(src), dalloc) }
	defer if !stream_direct { bytes.buffer_destroy(&buf) }
	raw_dst_w := out_stream_writer(osink) if stream_direct else bytes.buffer_to_stream(&buf)
	cap_w := Cap_Writer{dst = raw_dst_w, limit = out_cap, armed = true}
	dst_w := cap_writer(&cap_w)
	before_bytes := osink.total_written if stream_direct else u64(0)
	shared_stdout := !o.check && !o.in_place && !o.diff_preview
	if shared_stdout && to_e.family == .Yaml && o.to_render == .None && docs_written^ > 0 {
		if !write_all_to(dst_w, transmute([]u8)string("---\n")) {
			return fmt_write_fail(&cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
		}
	}
	dropped, key_fact, ferr := format_single_doc_to(dst_w, o, sc, src, sp, to_sp, ro, wopts, dalloc, guard_yaml_key_fact = guard_yaml_fmt, stderr_w = stderr_w, disp = disp)
	if key_fact {
		report_fmt_safety_refusal(ci_rep, stderr_w, disp, "yaml_key_fact", "YAML formatting would drop a key tag, anchor, or alias; refusing (use `edit` or an explicit conversion to drop it)")
		return EXIT_RUNTIME, false, false
	}
	if ferr != nil {
		if cap_w.exceeded {
			return fmt_write_fail(&cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
		}
		fcode := report_format_error(fmt_map_budget_err(ferr, o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
		return fcode, false, fcode == EXIT_USAGE
	}
	if guard_yaml_fmt && dropped & FMT_YAML_DATA_FACTS != {} {
		report_fmt_safety_refusal(ci_rep, stderr_w, disp, "yaml_data_facts", "YAML formatting would drop comments, tags, anchors, or aliases; refusing (use `edit` or an explicit conversion to drop them)")
		return EXIT_RUNTIME, false, false
	}
	if o.in_place && e.family == .Sheet && to_e.family == .Sheet && o.to_render == .None && (dropped & {.Formula, .Merge, .Style, .Hidden, .Table, .Defined_Name, .Auto_Filter} != {}) {
		report_fmt_safety_refusal(ci_rep, stderr_w, disp, "sheet_lossy", "in-place fmt on this spreadsheet would drop styles, merges, hidden content, formulas, tables, defined names, or auto-filters; use `stury edit -i` or write to a new file with `-o`")
		return EXIT_RUNTIME, false, false
	}
	after_bytes := osink.total_written if stream_direct else u64(bytes.buffer_length(&buf))
	last_b := osink.last_byte if stream_direct else (bytes.buffer_to_bytes(&buf)[bytes.buffer_length(&buf) - 1] if bytes.buffer_length(&buf) > 0 else 0)
	is_tabular_records := o.to_render == .None && (e.tabular || .Columnar_Buffered_Write in e.caps) && to_e.family == .Json && (o.to_framing == .Lines || o.to_framing == .Seq)
	if !to_e.binary && !o.to_jcs && !(is_tabular_records && after_bytes == before_bytes) && (after_bytes == before_bytes || last_b != '\n') {
		nl := [1]u8{'\n'}
		if !write_all_to(dst_w, nl[:]) {
			if cap_w.exceeded || stream_direct {
				return fmt_write_fail(&cap_w, stream_direct, osink, ci_rep, stderr_w, disp, cap_from_mem)
			}
		}
	}
	if stream_direct && osink.unbuffered && !out_stream_flush(osink) { return EXIT_USAGE, false, true }
	maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, dropped, to_sp)
	maybe_write_inferred_facts_note(o, ci_rep, stderr_w, disp, sp)
	docs_written^ += 1
	if stream_direct { return EXIT_OK, false, false }
	return fmt_commit_output(o, p, disp, src, bytes.buffer_to_bytes(&buf), to_e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep, iv = &v, ip = {ip_batch, ip_stage}, sc = sc, out_sp = schema_out_sp, out_fr = .Single, ro = ro, validate_schema = validate_schema)
}
