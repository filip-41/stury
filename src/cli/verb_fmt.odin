package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"
import "stury:stury"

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

@(private)
fmt_output_cap_bytes :: proc "contextless" (mem_budget, src_len: u64) -> (cap: u64, from_max_mem: bool) {
	amp := src_len * FMT_AMPLIFY_FACTOR if src_len <= max(u64) / FMT_AMPLIFY_FACTOR else max(u64)
	floor_cap := max(amp, FMT_AMPLIFY_FLOOR)
	if mem_budget > 0 && mem_budget < floor_cap {
		return mem_budget, true
	}
	return floor_cap, false
}

@(private)
fmt_can_stream_columnar_opts :: proc "contextless" (o: ^Options, to_e: engine.Format_Entry, has_rules: bool) -> bool {
	return o.to_render == .None && o.compress == .None && !to_e.tabular &&
		(to_e.family == .Parquet || to_e.family == .Arrow) &&
		o.schema_file == "" && !has_rules && !o.skip_bad && o.quarantine == "" && !o.has_range
}

@(private = "file")
fmt_refuse_second_doc :: proc(o: ^Options, to_name: string, osink: ^Out_Stream, stderr_w: io.Writer) {
	_ = out_stream_flush(osink)
	name := o.to_name if o.to_name != "" else to_name
	fmt.wprintf(stderr_w, "stury: error: --to %s writes one document: the input gave a second text; --in-place writes each file as its own\n", name)
}

@(private = "file")
fmt_report_empty_json :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string) {
	if ci_rep != nil {
		_ = ci_record_empty_json(ci_rep, disp)
	} else {
		fmt.wprintf(stderr_w, "stury: parse error (%s): empty input\n", disp)
	}
}

@(private = "file")
fmt_refuse_yaml_key_fact :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string) {
	report_fmt_safety_refusal(ci_rep, stderr_w, disp, "yaml_key_fact", "YAML formatting would drop a key tag, anchor, or alias; refusing (use `edit` or an explicit conversion to drop it)")
}

@(private = "file")
fmt_refuse_yaml_data_facts :: proc(ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string) {
	report_fmt_safety_refusal(ci_rep, stderr_w, disp, "yaml_data_facts", "YAML formatting would drop comments, tags, anchors, or aliases; refusing (use `edit` or an explicit conversion to drop them)")
}

@(private = "file")
Fmt_Emit_Ctx :: struct {
	o:                     ^Options,
	sc:                    ^schema.Compiled,
	disp:                  string,
	sp, to_sp:             engine.Spec,
	src_is_yaml:           bool,
	bstury_emit_seq:       bool,
	bstury_origin_framing: stury.Bstury_Framing,
	bstury_origin_fmt_id:  tape.Format_Id,
	to_e:                  engine.Format_Entry,
	eff_fr:          engine.Framing,
	ro:              tape.Options,
	wopts:           engine.Write_Options,
	to_one_doc:      bool,
	docs_written:    ^int,
	rec_emitted:     int,
	dropped:         tape.Facts,
	osink:           ^Out_Stream,
	stderr_w:        io.Writer,
	ci_rep:          ^CI_Report,
	cap_w:           ^Cap_Writer,
	dst_w:           io.Writer,
	fb_buf:          ^bytes.Buffer,
	stream_direct:   bool,
	cap_from_mem:    bool,
	no_snip:         bool,
	guard_yaml_fmt:  bool,
	validate_schema: bool,
	schema_sp:       engine.Spec,
	qw:              ^Quarantine_Writer,
	bad_cnt:         ^int,
	errs_shown:      int,
	max_errs_noted:  bool,
	bguard:          ^Locked_Allocator,
	alloc:           runtime.Allocator,
	balloc:          runtime.Allocator,
}

@(private = "file")
fmt_ensure_trailing_nl :: proc(c: ^Fmt_Emit_Ctx, after_bytes, before_bytes: u64, last_b: u8) -> (code: int, ok: bool, io_fatal: bool) {
	if after_bytes != before_bytes && last_b == '\n' { return EXIT_OK, true, false }
	nl := [1]u8{'\n'}
	if !write_all_to(c.dst_w, nl[:]) {
		fc, _, fio := fmt_write_fail(c)
		return fc, false, fio
	}
	return EXIT_OK, true, false
}

@(private)
fmt_need_tabular_records :: proc "contextless" (o: ^Options, e, to_e: engine.Format_Entry) -> bool {
	return o.to_render == .None && (e.tabular || .Columnar_Buffered_Write in e.caps) && to_e.family == .Json && (o.to_framing == .Lines || o.to_framing == .Seq)
}

@(private = "file")
fmt_is_empty_json_concat :: proc "contextless" (o: ^Options, e: engine.Format_Entry, fr, eff_fr: engine.Framing) -> bool {
	return e.family == .Json && fr == .Single && eff_fr == .Concatenated && !o.skip_bad
}

@(private)
is_single_doc_target :: proc "contextless" (o: ^Options, to_e: engine.Format_Entry, include_tabular := false) -> bool {
	return o.to_jcs || (include_tabular && to_e.tabular) || .Single_Doc_Write in to_e.caps || .Columnar_Buffered_Write in to_e.caps || to_e.family == .Bstury
}

@(private)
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
fmt_write_fail :: proc(c: ^Fmt_Emit_Ctx) -> (code: int, changed: bool, io_err: bool) {
	if c.cap_w.exceeded {
		if c.stream_direct { c.osink.cursor = 0 }
		report_fmt_cap_exceeded(c.ci_rep, c.stderr_w, c.disp, c.cap_from_mem)
		return EXIT_RUNTIME, false, false
	}
	if c.stream_direct { return EXIT_USAGE, false, true }
	fmt.wprintln(c.stderr_w, "stury: error: out of memory")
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
	// Spreadsheet writes are value-only: comments, formulas, merges, styles, hidden state, tables, defined names,
	// and auto-filters from a source workbook never reach the output. Warn loudly (even without `--facts`)
	// whenever a write to a spreadsheet target drops any of them.
	xl_subset := eff & SHEET_WORKBOOK_EXTRA_FACTS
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
		if stderr_w.procedure != nil {
			buf: [128]u8
			if labels := format_dropped_facts_labels(xl_subset, buf[:]); labels != "" {
				fmt.wprintf(stderr_w, "stury: warning (%s): spreadsheet output is value-only; dropped %s\n", disp, labels)
			}
		}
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

// Prints a warning when a spreadsheet read encountered formula cells without cached values.
@(private)
maybe_warn_missing_cached_formulas :: proc(stderr_w: io.Writer, disp: string, flags: tape.Doc_Flags) {
	if stderr_w.procedure == nil || .Missing_Cached_Formulas not_in flags { return }
	fmt.wprintf(stderr_w, "stury: warning (%s): formula cells with no cached values were read as null (run stury inspect for details)\n", disp)
}

@(private)
Zero_Indent_Writer :: struct {
	dst:           io.Writer,
	at_line_start: bool,
}

// Strips leading indentation spaces after every newline from strict JSON pretty output (`indent = 1`)
// to produce jq-compatible `--indent 0` formatting without a separate JSON tree walker.
@(private)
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
	if locked_allocator_exceeded(bguard) {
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
	if te, is_t := err.(tape.Error); is_t {
		return fmt_map_tape_budget_err(te, o, bguard)
	}
	if locked_allocator_exceeded(bguard) {
		return tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory})
	}
	if o != nil && o.budget.memory > 0 {
		if we, is_w := err.(engine.Write_Error); is_w {
			if _, is_a := we.(runtime.Allocator_Error); is_a {
				return tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory})
			}
		}
	}
	return err
}

@(private = "file")
write_built_doc_to :: proc(
	dst_w: io.Writer,
	doc: ^tape.Document,
	o: ^Options,
	sc: ^schema.Compiled,
	sp, to_sp: engine.Spec,
	ro: tape.Options,
	wopts: engine.Write_Options,
	alloc: runtime.Allocator,
	guard_yaml_key_fact := false,
	stderr_w: io.Writer = {},
	disp := "",
	bstury_origin_framing: stury.Bstury_Framing = .Single,
	bstury_origin_fmt_id: tape.Format_Id = 0,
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
	need_tabular_records := fmt_need_tabular_records(o, e, to_e)
	need_dsv_grow := o.to_render == .None && to_e.tabular && eff_wopts.grow_header
	if need_sheet_warn {
		maybe_warn_missing_cached_formulas(stderr_w, disp, doc.flags)
	}
	if guard_yaml_key_fact && doc_has_yaml_key_fact(doc) {
		return {}, true, nil
	}
	if perr := engine.postprocess_xml_doc(doc, .Schema if need_xml_schema else {}, sc.description if need_xml_schema else nil, need_with_attrs, alloc); perr != nil {
		return {}, false, perr
	}
	if o.to_render != .None {
		if werr := write_doc_render_to(dst_w, doc, o.to_render, cli_render_opts(o), alloc); werr != nil {
			return {}, false, werr
		}
		return doc_fact_kinds(doc), false, nil
	}
	if to_e.family == .Bstury {
		wdr, werr := engine.bstury_write_to(eff_w, doc, .Bstury, eff_wopts, {
			compression       = .Zstd if o.compress == .Zstd else .None,
			compression_level = int(o.compress_level),
			origin_framing    = bstury_origin_framing,
			origin_format_id  = bstury_origin_fmt_id,
			preserve_styles   = true,
			preserve_archive  = true,
			exact_numbers     = true,
		}, alloc)
		if werr != nil { return wdr, false, werr }
		return wdr, false, nil
	}
	if need_dsv_grow {
		one_doc := [1]tape.Document{doc^}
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
		if terr := engine.tokens_of(doc, tape.ROOT, &tt, engine.token_tape_take, alloc); terr != nil {
			return {}, false, terr
		}
		engine.token_tape_absorb_flags(&tt, doc.flags)
		mdoc, derr := engine.token_tape_document(&tt)
		if derr != nil { return {}, false, engine.Write_Error(derr) }
		wdr, werr := engine.write_to(eff_w, &mdoc, to_sp, eff_wopts, alloc)
		if werr != nil { return wdr, false, werr }
		return wdr, false, nil
	}
	if need_tabular_records && len(doc.nodes) > 0 && doc.nodes[0].kind == .Array {
		row_wopts := eff_wopts
		row_wopts.indent = 0
		row_wopts.tab = false
		row_wopts.framing = .Seq if o.to_framing == .Seq else .Lines
		wdr, werr := engine.write_json_array_records_to(eff_w, doc, to_sp, row_wopts, alloc)
		if werr != nil { return wdr, false, werr }
		return wdr, false, nil
	}
	wdr, werr := engine.write_to(eff_w, doc, to_sp, eff_wopts, alloc, ro.runner, schema_desc = sc.description if need_schema_write else nil)
	if werr != nil { return wdr, false, werr }
	return wdr, false, nil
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
	bstury_origin_framing: stury.Bstury_Framing = .Single,
	bstury_origin_fmt_id: tape.Format_Id = 0,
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
	need_tabular_records := fmt_need_tabular_records(o, e, to_e)
	need_dsv_grow := o.to_render == .None && to_e.tabular && eff_wopts.grow_header
	need_bstury_write := o.to_render == .None && to_e.family == .Bstury
	if need_tabular_records && e.tabular && to_e.id == .Json && o.to_framing == .Lines && !o.sort_keys && !o.ascii && !o.to_jcs {
		if handled, ferr := engine.format_dsv_ndjson_to(eff_w, src, sp, ro, alloc); handled {
			return {}, false, ferr
		}
	}
	if o.to_render != .None || need_xml_schema || need_with_attrs || need_yaml_materialize || need_tabular_records || need_dsv_grow || guard_yaml_key_fact || need_sheet_warn || need_schema_write || need_bstury_write {
		doc, berr := engine.build(src, sp, ro, alloc)
		if berr != nil { return {}, false, berr }
		defer tape.destroy_document(&doc)
		return write_built_doc_to(dst_w, &doc, o, sc, sp, to_sp, ro, wopts, alloc, guard_yaml_key_fact = guard_yaml_key_fact, stderr_w = stderr_w, disp = disp, bstury_origin_framing = bstury_origin_framing, bstury_origin_fmt_id = bstury_origin_fmt_id)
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
		if vit.is_bstury {
			d, berr := rec_loop_build_doc(&vit, rec, ro, alloc)
			if berr != nil {
				_ = report_tape_error(ci_rep, stderr_w, disp, berr, src, sp, no_snippet = no_snip)
				return EXIT_RUNTIME
			}
			rc := check_bytes_schema(o, sc, disp, src, sp, vrec_no, nil, osink, stderr_w, alloc, src, rinfo.lo, &errs_shown, &max_errs_noted, ci_rep = ci_rep, pre_doc = &d)
			tape.destroy_document(&d)
			if ci_rep != nil && ci_rep.oom { return EXIT_RUNTIME }
			vworst = max(vworst, rc)
			continue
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
fmt_finish_emit :: proc(
	c: ^Fmt_Emit_Ctx,
	dr: tape.Facts,
	key_fact: bool,
	ferr: engine.Format_Error,
	err_src, place_src: []u8,
	place_off, before_bytes: u64,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	suppress_empty_nl := false,
) -> (code: int, ok: bool, io_fatal: bool) {
	if key_fact {
		fmt_refuse_yaml_key_fact(c.ci_rep, c.stderr_w, c.disp)
		return EXIT_RUNTIME, false, false
	}
	if ferr != nil {
		if c.cap_w.exceeded {
			fc, _, fio := fmt_write_fail(c)
			return fc, false, fio
		}
		if c.stream_direct { _ = out_stream_flush(c.osink) }
		eff_ferr := fmt_map_budget_err(ferr, c.o, c.bguard)
		fcode := report_format_error(eff_ferr, c.disp, err_src, c.sp, c.osink if c.stream_direct else nil, c.stderr_w, c.alloc, place_src, place_off, to_sp = c.to_sp, ro = c.ro, ci_rep = c.ci_rep, no_snippet = c.no_snip, line_offset = line_offset, col_offset = col_offset)
		return fcode if c.stream_direct else EXIT_RUNTIME, false, c.stream_direct && fcode == EXIT_USAGE
	}
	c.dropped += dr
	after_bytes := c.osink.total_written if c.stream_direct else u64(bytes.buffer_length(c.fb_buf))
	last_b := c.osink.last_byte if c.stream_direct else (bytes.buffer_to_bytes(c.fb_buf)[bytes.buffer_length(c.fb_buf) - 1] if bytes.buffer_length(c.fb_buf) > 0 else 0)
	if !c.to_e.binary && !c.o.to_jcs && !(suppress_empty_nl && after_bytes == before_bytes) {
		if nc, nok, nio := fmt_ensure_trailing_nl(c, after_bytes, before_bytes, last_b); !nok {
			return nc, false, nio
		}
	}
	if c.stream_direct && c.osink.unbuffered && !out_stream_flush(c.osink) { return EXIT_USAGE, false, true }
	c.rec_emitted += 1
	c.docs_written^ += 1
	return EXIT_OK, true, false
}

@(private = "file")
Fmt_Spill_Guard :: struct {
	dst:          io.Writer,
	osink:        ^Out_Stream,
	cap_w:        ^Cap_Writer,
	start_written: u64,
	dry_run:      proc(user: rawptr, room: u64) -> bool,
	user:         rawptr,
	checked:      bool,
}

@(private = "file")
fmt_spill_guard_writer :: proc(g: ^Fmt_Spill_Guard) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		sg := (^Fmt_Spill_Guard)(data)
		#partial switch mode {
		case .Query:
			return io.query_utility({.Write})
		case .Write:
			if !sg.checked && sg.cap_w != nil && sg.cap_w.armed && sg.osink != nil && sg.osink.total_written == u64(sg.osink.cursor) {
				would_spill := sg.osink.unbuffered || (len(p) + sg.osink.cursor >= len(sg.osink.buf))
				if would_spill {
					sg.checked = true
					room := sg.cap_w.limit - min(sg.start_written, sg.cap_w.limit)
					if !sg.dry_run(sg.user, room) {
						sg.cap_w.exceeded = true
						sg.osink.cursor = 0
						return 0, .Short_Write
					}
				}
			}
			n, err := io.write(sg.dst, p)
			return i64(n), err
		}
		return 0, .Empty
	}
	return {procedure = stream_proc, data = g}
}

@(private = "file")
Fmt_Rec_Dry_Run :: struct {
	c:             ^Fmt_Emit_Ctx,
	rec:           []u8,
	is_single_doc: bool,
}

@(private = "file")
fmt_rec_dry_run_ok :: proc(user: rawptr, room: u64) -> bool {
	dr := (^Fmt_Rec_Dry_Run)(user)
	c := dr.c
	cw := Count_Writer{limit = room}
	_, _, _ = format_single_doc_to(count_writer(&cw), c.o, c.sc, dr.rec, c.sp, c.to_sp, c.ro, c.wopts, c.balloc, guard_yaml_key_fact = c.guard_yaml_fmt, bstury_origin_framing = c.bstury_origin_framing, bstury_origin_fmt_id = c.bstury_origin_fmt_id)
	return !cw.exceeded
}

@(private = "file")
Fmt_Doc_Dry_Run :: struct {
	c:   ^Fmt_Emit_Ctx,
	doc: ^tape.Document,
}

@(private = "file")
fmt_doc_dry_run_ok :: proc(user: rawptr, room: u64) -> bool {
	dr := (^Fmt_Doc_Dry_Run)(user)
	c := dr.c
	cw := Count_Writer{limit = room}
	_, _, _ = write_built_doc_to(count_writer(&cw), dr.doc, c.o, c.sc, c.sp, c.to_sp, c.ro, c.wopts, c.balloc, guard_yaml_key_fact = c.guard_yaml_fmt, bstury_origin_framing = c.bstury_origin_framing, bstury_origin_fmt_id = c.bstury_origin_fmt_id)
	return !cw.exceeded
}

@(private = "file")
fmt_emit_record :: proc(
	c: ^Fmt_Emit_Ctx,
	rec, place_src: []u8,
	place_off: u64,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	suppress_empty_nl := false,
	is_single_doc := false,
) -> (code: int, ok: bool, io_fatal: bool) {
	if c.to_one_doc && c.docs_written^ >= 1 {
		fmt_refuse_second_doc(c.o, c.to_e.name, c.osink, c.stderr_w)
		return EXIT_RUNTIME, false, false
	}
	shared_stdout := !c.o.check && !c.o.in_place && !c.o.diff_preview
	prefix: []u8
	if !is_single_doc && (c.o.to_framing == .Seq || (!c.o.has_to && c.eff_fr == .Seq)) && c.wopts.framing != .Seq {
		rs := [1]u8{0x1e}
		if !write_all_to(c.dst_w, rs[:]) {
			fc, _, fio := fmt_write_fail(c)
			return fc, false, fio
		}
	} else if c.to_e.family == .Yaml && c.o.to_render == .None && ((shared_stdout && c.docs_written^ > 0) || c.rec_emitted > 0) && !(c.src_is_yaml && yaml_has_doc_start(rec)) {
		prefix = transmute([]u8)string("---\n")
	}
	if len(prefix) > 0 && !write_all_to(c.dst_w, prefix) {
		fc, _, fio := fmt_write_fail(c)
		return fc, false, fio
	}
	before_bytes := c.osink.total_written if c.stream_direct else u64(bytes.buffer_length(c.fb_buf))
	emit_w := c.dst_w
	dr_ctx := Fmt_Rec_Dry_Run{c = c, rec = rec, is_single_doc = is_single_doc}
	sg := Fmt_Spill_Guard{dst = c.dst_w, osink = c.osink, cap_w = c.cap_w, start_written = c.cap_w.written, dry_run = fmt_rec_dry_run_ok, user = &dr_ctx}
	if c.stream_direct && c.cap_w.armed && c.osink != nil && c.osink.total_written == u64(c.osink.cursor) {
		emit_w = fmt_spill_guard_writer(&sg)
	}
	dr, key_fact, ferr := format_single_doc_to(emit_w, c.o, c.sc, rec, c.sp, c.to_sp, c.ro, c.wopts, c.balloc, guard_yaml_key_fact = c.guard_yaml_fmt, stderr_w = c.stderr_w if is_single_doc else {}, disp = c.disp if is_single_doc else "", bstury_origin_framing = c.bstury_origin_framing, bstury_origin_fmt_id = c.bstury_origin_fmt_id)
	return fmt_finish_emit(c, dr, key_fact, ferr, rec, place_src, place_off, before_bytes, line_offset, col_offset, suppress_empty_nl)
}

@(private = "file")
fmt_emit_doc :: proc(
	c: ^Fmt_Emit_Ctx,
	doc: ^tape.Document,
	place_src: []u8,
	place_off: u64,
) -> (code: int, ok: bool, io_fatal: bool) {
	if c.to_one_doc && c.docs_written^ >= 1 {
		fmt_refuse_second_doc(c.o, c.to_e.name, c.osink, c.stderr_w)
		return EXIT_RUNTIME, false, false
	}
	shared_stdout := !c.o.check && !c.o.in_place && !c.o.diff_preview
	if (c.bstury_emit_seq || c.o.to_framing == .Seq) && c.wopts.framing != .Seq {
		rs := [1]u8{0x1e}
		if !write_all_to(c.dst_w, rs[:]) {
			fc, _, fio := fmt_write_fail(c)
			return fc, false, fio
		}
	}
	need_yaml_sep := c.to_e.family == .Yaml && c.o.to_render == .None && ((shared_stdout && c.docs_written^ > 0) || c.rec_emitted > 0)
	before_bytes := c.osink.total_written if c.stream_direct else u64(bytes.buffer_length(c.fb_buf))
	dr: tape.Facts
	key_fact: bool
	ferr: engine.Format_Error
	if need_yaml_sep {
		ybuf: bytes.Buffer
		bytes.buffer_init_allocator(&ybuf, 0, 256, c.balloc)
		defer bytes.buffer_destroy(&ybuf)
		dr, key_fact, ferr = write_built_doc_to(bytes.buffer_to_stream(&ybuf), doc, c.o, c.sc, c.sp, c.to_sp, c.ro, c.wopts, c.balloc, guard_yaml_key_fact = c.guard_yaml_fmt, stderr_w = c.stderr_w, disp = c.disp, bstury_origin_framing = c.bstury_origin_framing, bstury_origin_fmt_id = c.bstury_origin_fmt_id)
		if ferr == nil && !key_fact {
			yb := bytes.buffer_to_bytes(&ybuf)
			if !yaml_has_doc_start(yb) && !write_all_to(c.dst_w, transmute([]u8)string("---\n")) {
				fc, _, fio := fmt_write_fail(c)
				return fc, false, fio
			}
			if !write_all_to(c.dst_w, yb) {
				fc, _, fio := fmt_write_fail(c)
				return fc, false, fio
			}
		}
	} else {
		emit_w := c.dst_w
		dr_ctx := Fmt_Doc_Dry_Run{c = c, doc = doc}
		sg := Fmt_Spill_Guard{dst = c.dst_w, osink = c.osink, cap_w = c.cap_w, start_written = c.cap_w.written, dry_run = fmt_doc_dry_run_ok, user = &dr_ctx}
		if c.stream_direct && c.cap_w.armed && c.osink != nil && c.osink.total_written == u64(c.osink.cursor) {
			emit_w = fmt_spill_guard_writer(&sg)
		}
		dr, key_fact, ferr = write_built_doc_to(emit_w, doc, c.o, c.sc, c.sp, c.to_sp, c.ro, c.wopts, c.balloc, guard_yaml_key_fact = c.guard_yaml_fmt, stderr_w = c.stderr_w, disp = c.disp, bstury_origin_framing = c.bstury_origin_framing, bstury_origin_fmt_id = c.bstury_origin_fmt_id)
	}
	return fmt_finish_emit(c, dr, key_fact, ferr, place_src, place_src, place_off, before_bytes)
}

@(private = "file")
Fmt_Rec_Action :: enum u8 { Emit, Skip, Fail }

@(private = "file", optimization_mode = "favor_size")
fmt_skip_bad_record :: proc(
	c: ^Fmt_Emit_Ctx, flush_osink: bool,
	err: tape.Error, rec, place_src: []u8, place_off: u64,
	rec_no: i64, line_offset: i64 = 0, use_place: bool = true,
) {
	if flush_osink { _ = out_stream_flush(c.osink) }
	if use_place {
		_ = report_tape_error(c.ci_rep, c.stderr_w, c.disp, err, rec, c.sp, ignoring = true, place_src = place_src, place_off = place_off, no_snippet = c.no_snip, line_offset = line_offset)
	} else {
		_ = report_tape_error(c.ci_rep, c.stderr_w, c.disp, err, place_src, c.sp, ignoring = true, no_snippet = c.no_snip, line_offset = line_offset)
	}
	if c.qw != nil && c.qw.active {
		_ = quarantine_write_bad(c.qw, rec_no, c.disp, err, rec, c.sp, c.alloc, place_src, place_off if use_place else 0, line_offset = line_offset)
	}
	if c.bad_cnt != nil { c.bad_cnt^ += 1 }
}

@(private = "file", optimization_mode = "favor_size")
fmt_prepare_framed_record :: proc(
	c: ^Fmt_Emit_Ctx,
	rec, place_src: []u8, place_off: u64, err: tape.Error, rec_no: i64,
	flush_osink, schema_always, validate_when_skip_bad: bool,
	line_offset: i64 = 0,
) -> (action: Fmt_Rec_Action, exit_code: int) {
	if err != nil {
		if c.o.skip_bad {
			fmt_skip_bad_record(c, flush_osink, err, rec, place_src, 0, rec_no, line_offset = line_offset, use_place = false)
			return .Skip, EXIT_OK
		}
		if flush_osink { _ = out_stream_flush(c.osink) }
		_ = report_tape_error(c.ci_rep, c.stderr_w, c.disp, err, place_src, c.sp, no_snippet = c.no_snip, line_offset = line_offset)
		return .Fail, EXIT_RUNTIME
	}
	if c.sc != nil && c.validate_schema && (c.o.skip_bad || schema_always) {
		chk_sp := c.schema_sp if c.schema_sp != nil else c.sp
		rc := check_bytes_schema(c.o, c.sc, c.disp, rec, chk_sp, rec_no, c.qw, c.osink, c.stderr_w, c.alloc, place_src, place_off, &c.errs_shown, &c.max_errs_noted, ci_rep = c.ci_rep, line_offset = line_offset)
		if rc != EXIT_OK || (c.ci_rep != nil && c.ci_rep.oom) {
			if c.o.skip_bad && (rc == EXIT_FALSY || rc == EXIT_RUNTIME) && (c.ci_rep == nil || !c.ci_rep.oom) {
				if c.bad_cnt != nil { c.bad_cnt^ += 1 }
				return .Skip, EXIT_OK
			}
			if flush_osink { _ = out_stream_flush(c.osink) }
			return .Fail, rc if rc != EXIT_OK else EXIT_RUNTIME
		}
	} else if validate_when_skip_bad && c.o.skip_bad {
		if verr := engine.validate(rec, c.sp, c.ro); verr != nil {
			fmt_skip_bad_record(c, flush_osink, verr, rec, place_src, place_off, rec_no, line_offset = line_offset)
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
	bs, bok, data_err := open_stdin_byte_stream_ci(ci_rep, o, sp, is_pipe, osink, stderr_w, alloc)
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

	out_cap, cap_from_mem := fmt_output_cap_bytes(o.budget.memory, 0)
	if is_json_pipe && !file_spec_is_explicit(o, "-", alloc) {
		_, _, was_probed, perr := byte_stream_probe_format(&bs, alloc)
		if perr != nil {
			report_stdin_read_error(osink, stderr_w, perr)
			return EXIT_USAGE, false, false
		}
		if was_probed {
			drained, dok, ddata := byte_stream_take_drained(&bs, disp, o.budget.memory, stderr_w, alloc)
			if !dok {
				return EXIT_RUNTIME if ddata else EXIT_USAGE, false, false
			}
			defer delete(drained, alloc)
			return fmt_one_file(o, sc, "-", drained, osink, stderr_w, runner, to_one_doc, docs_written, alloc, false, nil, ci_rep, diff_alloc, validate_schema, qw = qw, bad_cnt = bad_cnt, bguard = bguard)
		}
	}
	cap_w := Cap_Writer{dst = out_stream_writer(osink), limit = out_cap, armed = true}
	dst_w := cap_writer(&cap_w)
	sp_e, _ := engine.entry_of_spec(sp)
	ectx := Fmt_Emit_Ctx{
		o = o, sc = sc, disp = disp, sp = sp, to_sp = to_sp, src_is_yaml = sp_e.family == .Yaml,
		to_e = to_e, eff_fr = eff_fr, ro = ro, wopts = wopts,
		to_one_doc = to_one_doc, docs_written = docs_written,
		osink = osink, stderr_w = stderr_w, ci_rep = ci_rep,
		cap_w = &cap_w, dst_w = dst_w, stream_direct = true,
		cap_from_mem = cap_from_mem, no_snip = no_snip,
		validate_schema = validate_schema, qw = qw, bad_cnt = bad_cnt,
		bguard = bguard, alloc = alloc, balloc = alloc,
	}
	rec_no := i64(0)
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
			if bs.budget_exceeded { _ = out_stream_flush(osink); return report_stream_budget_ci(ci_rep, stderr_w), false, false }
			if bs.err != nil {
				report_stdin_read_error(osink, stderr_w, bs.err)
				return EXIT_USAGE, false, false
			}
			if !has { break }
			if fr == .Seq && !o.skip_bad && !seq_check_leading_rs_chunk(batch, &seen_seq_rs) {
				_ = out_stream_flush(osink)
				return report_seq_missing_rs(stderr_w, disp), false, false
			}
			bytes_read += u64(len(batch))
			if !ectx.cap_from_mem { cap_w.limit, ectx.cap_from_mem = fmt_output_cap_bytes(o.budget.memory, bytes_read) }

			it, ok := rec_loop_open(batch, sp, eff_fr, ro, o.skip_bad, disp, rec_err_w, alloc, no_snippet = no_snip, line_offset = line_base - 1, allow_bom = false)
			if !ok {
				_ = out_stream_flush(osink)
				if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, batch, sp, no_snippet = no_snip, line_offset = line_base - 1) }
				return EXIT_RUNTIME, false, false
			}
			for rec, rinfo, err in rec_loop_next(&it) {
				rec_no += 1
				act, arc := fmt_prepare_framed_record(&ectx, rec, batch, rinfo.lo, err, rec_no, flush_osink = true, schema_always = true, validate_when_skip_bad = true, line_offset = line_base - 1)
				if act == .Skip { continue }
				if act == .Fail { rec_loop_close(&it); return arc, false, false }
				if ectx.cap_from_mem && !to_one_doc { cap_w.written = 0 }
				ecode, eok, eio := fmt_emit_record(&ectx, rec, batch, rinfo.lo, line_offset = line_base - 1)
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
			if bs.budget_exceeded { _ = out_stream_flush(osink); return report_stream_budget_ci(ci_rep, stderr_w), false, false }
			if rerr != nil {
				report_stdin_read_error(osink, stderr_w, rerr)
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
			if !ectx.cap_from_mem { cap_w.limit, ectx.cap_from_mem = fmt_output_cap_bytes(o.budget.memory, bytes_read) }
			rec_no += 1
			if sc != nil && validate_schema {
				rc := check_bytes_schema(o, sc, disp, span, sp, rec_no, nil, osink, stderr_w, alloc, nil, 0, &ectx.errs_shown, &ectx.max_errs_noted, ci_rep = ci_rep, line_offset = start_line, col_offset = start_col)
				if rc != EXIT_OK || (ci_rep != nil && ci_rep.oom) {
					_ = out_stream_flush(osink)
					return rc if rc != EXIT_OK else EXIT_RUNTIME, false, false
				}
			}
			if ectx.cap_from_mem && !to_one_doc { cap_w.written = 0 }
			ecode, eok, eio := fmt_emit_record(&ectx, span, nil, 0, line_offset = start_line, col_offset = start_col)
			if !eok { return ecode, false, eio }
		}
	}

	if ectx.rec_emitted == 0 && fr == .Single {
		fmt_report_empty_json(ci_rep, stderr_w, disp)
		return EXIT_RUNTIME, false, false
	}
	maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, ectx.dropped, to_sp)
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
		d, berr := rec_loop_build_doc(&it, rec, ro, alloc)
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
	docs_written: ^int,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	ci_rep: ^CI_Report,
	alloc: runtime.Allocator,
	bguard: ^Locked_Allocator = nil,
) -> (streamed: bool, code: int, io_fatal: bool) {
	ps: engine.Stream_Prescan
	if !engine.prescan_init(&ps, to_sp, alloc) {
		return false, EXIT_OK, false
	}
	defer engine.prescan_destroy(&ps)

	Prescan_Ctx :: struct {
		ps:  ^engine.Stream_Prescan,
		err: runtime.Allocator_Error,
	}
	pctx := Prescan_Ctx{ps = &ps}
	prescan_doc :: proc(ctx: rawptr, doc: ^tape.Document) -> bool {
		pc := (^Prescan_Ctx)(ctx)
		ok, err := engine.prescan_add(pc.ps, doc, tape.ROOT)
		if err != nil {
			pc.err = err
			return false
		}
		return ok
	}
	prescan_docs :: proc(ctx: rawptr, docs: []tape.Document) -> bool {
		pc := (^Prescan_Ctx)(ctx)
		ok, err := engine.prescan_add_docs(pc.ps, docs)
		if err != nil {
			pc.err = err
			return false
		}
		return ok
	}
	if !fmt_walk_columnar_records(src, sp, ro, iter_fr, e.tabular, disp, stderr_w, ci_rep, no_snip, false, alloc, &pctx, prescan_doc, prescan_docs) {
		if pctx.err != nil {
			fcode := report_format_error(fmt_map_budget_err(engine.Format_Error(tape.Error(pctx.err)), o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
			return true, fcode, fcode == EXIT_USAGE
		}
		return false, EXIT_OK, false
	}

	cap_w := Cap_Writer{dst = out_stream_writer(osink), limit = out_cap, armed = true}
	sw: engine.Stream_Writer
	defer engine.stream_writer_destroy(&sw)
	begun, berr := engine.stream_writer_begin_prescan(&sw, &ps, cap_writer(&cap_w), wopts, alloc)
	if berr != nil {
		if cap_w.exceeded {
			report_fmt_cap_exceeded(ci_rep, stderr_w, disp, cap_from_mem)
			_ = out_stream_flush(osink)
			return true, EXIT_RUNTIME, false
		}
		fcode := report_format_error(fmt_map_budget_err(berr, o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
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
	arena_block := int(min(u64(1 << 20), o.budget.memory)) if o.budget.memory > 0 else (1 << 20)
	mem.dynamic_arena_init(&c.arena, alloc, alloc, block_size = arena_block)
	defer {
		engine.token_tape_drop(&c.tokens)
		mem.dynamic_arena_destroy(&c.arena)
	}
	if !chunk_start(&c) {
		_ = report_format_error(fmt_map_budget_err(c.err, o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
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
			fcode = report_format_error(fmt_map_budget_err(c.err, o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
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
	sp, fr, explicit_spec := detect_file_spec_info(o, p, alloc)
	e, _ := engine.entry_of_spec(sp)
	to_sp := o.to_spec if o.has_to else sp
	to_e, _ := engine.entry_of_spec(to_sp)
	schema_in_sp, schema_out_sp := sp, to_sp
	preserve_yaml_merge := apply_yaml_merge_preserve(o, &sp, &to_sp, &e, &to_e)
	stream_direct := !o.check && !o.in_place && !o.diff_preview
	is_xml_root := o.to_render == .None && to_e.family == .Xml && o.xml_root != ""
	if !o.has_range && !o.to_jcs && p == "-" && stdin_override == nil && stream_direct && e.id == .Json &&
	   !(o.schema_table != "" && o.schema_file == "") &&
	   o.to_render == .None && !to_e.tabular && .Columnar_Buffered_Write not_in to_e.caps && to_e.family != .Bstury && !is_xml_root {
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
	eff_to_one_doc := to_one_doc
	bstury_emit_seq := false
	bstury_emit_lines := false
	bstury_origin_framing := engine.bstury_framing_of(fr)
	bstury_origin_fmt_id := tape.Format_Id(0)
	if e.family == .Bstury {
		if info, perr := stury.peek_bstury(src); perr.kind == .None {
			bstury_origin_framing = info.origin_framing
			bstury_origin_fmt_id = info.origin_format_id
			if !o.has_to && o.to_render == .None && !o.in_place && !o.check && !o.diff_preview {
				to_sp = engine.spec_of_id(.Json)
				if orig, ok_orig := engine.bstury_origin_entry({origin_format_id = info.origin_format_id}); ok_orig {
					to_sp = orig.spec
				}
				to_e, _ = engine.entry_of_spec(to_sp)
				schema_out_sp = to_sp
				if to_e.binary && o.stdout_is_tty {
					fmt.wprintf(stderr_w, "stury: refusing to write binary %s output to a terminal; redirect stdout or pipe to a file/command\n", to_e.name)
					return EXIT_USAGE, false, false
				}
				if o.to_jcs || .Single_Doc_Write in to_e.caps || .Columnar_Buffered_Write in to_e.caps {
					eff_to_one_doc = true
				}
			}
			if info.origin_framing == .Seq && (!o.has_to || to_e.family == .Json) {
				bstury_emit_seq = true
			}
			if info.origin_framing == .Lines && (!o.has_to || to_e.family == .Json) {
				bstury_emit_lines = true
			}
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
	if !require_schema_for_table(o, sc, stderr_w) { return EXIT_USAGE, false, false }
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
	if guard_yaml_fmt && yaml_is_empty_or_comments(src) && !is_empty_after_bom(src) {
		report_fmt_safety_refusal(ci_rep, stderr_w, disp, "yaml_comment_only", "YAML input contains only comments; refusing to erase it")
		return EXIT_RUNTIME, false, false
	}

	want_compact_default := !eff_o.indent_set && (eff_o.to_framing == .Lines || bstury_emit_lines || (!eff_o.has_to && fr == .Lines))
	wopts := make_write_opts(&eff_o, to_sp, 0 if want_compact_default else eff_o.indent)
	if bstury_emit_lines && to_e.family == .Json && !eff_o.indent_set && !eff_o.tab && eff_o.to_framing == .Single {
		wopts.framing = .Lines
		wopts.indent = 0
	}
	if preserve_yaml_merge {
		ro_y, _ := ro.format.(tape.Yaml_Options)
		ro_y.no_merge = true
		ro.format = ro_y
		w_y, _ := wopts.format.(tape.Yaml_Options)
		w_y.no_merge = true
		wopts.format = w_y
	}
	if e.family == .Sheet && (to_e.family == .Sheet || to_e.family == .Bstury) && eff_o.sheet_in.sheet == "" && !eff_o.sheet_in.all_sheets && eff_o.out_sheet == "" {
		fr = .Single
		so := eff_o.sheet_in
		so.no_header = eff_o.dsv_in.no_header
		so.all_sheets = true
		ro.format = so
	}

	no_snip := len(o.redact_paths) > 0
	if e.family == .Json && fr == .Single && is_empty_after_bom(src) {
		fmt_report_empty_json(ci_rep, stderr_w, disp)
		return EXIT_RUNTIME, false, false
	}

	out_cap, cap_from_mem := fmt_output_cap_bytes(o.budget.memory, u64(len(src)))
	if o.has_range {
		if sc != nil && validate_schema {
			if chk := check_bytes_schema(o, sc, disp, src, schema_in_sp, 1, nil, osink, stderr_w, alloc, ci_rep = ci_rep, xml_transcoded = v.transcoded); chk != EXIT_OK {
				return chk, false, false
			}
		}
		rng_out, rng_drop, rng_err, ferr := engine.format_range(src, sp, o.range_spec, ro, wopts, dalloc)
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
			fcode := report_format_error(fmt_map_budget_err(ferr, o, bguard), disp, src, sp, osink if stream_direct else nil, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
			return fcode if stream_direct else EXIT_RUNTIME, false, stream_direct && fcode == EXIT_USAGE
		}
		defer delete(rng_out, dalloc)
		if guard_yaml_fmt && rng_drop & FMT_YAML_DATA_FACTS != {} {
			fmt_refuse_yaml_data_facts(ci_rep, stderr_w, disp)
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
	stream_parquet := stream_direct && fmt_can_stream_columnar_opts(o, to_e, false) && sc == nil && (!e.tabular || stream_dups_ok) && out_stream_is_regular_file(osink, alloc)
	iter_fr := engine.Framing.Lines if (stream_parquet && e.tabular) else eff_fr

	if stream_parquet && (e.tabular || iter_fr == .Lines || iter_fr == .Seq || iter_fr == .Concatenated) {
		if iter_fr == .Seq && !seq_has_valid_leading_rs(src) {
			_ = out_stream_flush(osink)
			return report_seq_missing_rs(stderr_w, disp), false, false
		}
		if streamed, scode, sio := fmt_stream_columnar(o, src, disp, sp, to_sp, e, to_e, iter_fr, ro, wopts, out_cap, cap_from_mem, no_snip, docs_written, osink, stderr_w, ci_rep, dalloc, bguard); streamed {
			return scode, false, sio
		}
	}

	ectx := Fmt_Emit_Ctx{
		o = o, sc = sc, disp = disp, sp = sp, to_sp = to_sp, src_is_yaml = e.family == .Yaml,
		bstury_emit_seq = bstury_emit_seq, bstury_origin_framing = bstury_origin_framing, bstury_origin_fmt_id = bstury_origin_fmt_id,
		to_e = to_e, eff_fr = eff_fr, ro = ro, wopts = wopts,
		to_one_doc = eff_to_one_doc, docs_written = docs_written,
		osink = osink, stderr_w = stderr_w, ci_rep = ci_rep,
		cap_from_mem = cap_from_mem, no_snip = no_snip,
		guard_yaml_fmt = guard_yaml_fmt, validate_schema = validate_schema, schema_sp = schema_in_sp,
		qw = qw, bad_cnt = bad_cnt, bguard = bguard, alloc = alloc, balloc = dalloc,
	}

	if !e.tabular && (eff_fr == .Lines || eff_fr == .Seq || eff_fr == .Concatenated) {
		if eff_fr == .Seq && !o.skip_bad && !seq_has_valid_leading_rs(src) {
			if stream_direct { _ = out_stream_flush(osink) }
			return report_seq_missing_rs(stderr_w, disp), false, false
		}
		// Validate all records against schema before writing anything (keeps `--in-place` untouched on failure).
		// Under `--skip-bad`, per-record schema validation happens inside the conversion loop below so valid records still pass through.
		if sc != nil && validate_schema && !o.skip_bad {
			if vworst := fmt_check_records_schema(o, sc, disp, src, schema_in_sp, eff_fr, ro, osink, stderr_w, alloc, ci_rep, no_snip); vworst != EXIT_OK {
				return vworst, false, false
			}
		}

		it, ok := rec_loop_open(src, sp, eff_fr, ro, o.skip_bad, disp, rec_err_w, alloc, no_snippet = no_snip)
		if !ok {
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.open_err, src, sp, no_snippet = no_snip) }
			return EXIT_RUNTIME, false, false
		}
		defer rec_loop_close(&it)
		if o.to_render != .None || to_e.tabular || .Columnar_Buffered_Write in to_e.caps || to_e.family == .Bstury || is_xml_root {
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
			for rec, rinfo, err in rec_loop_next(&it) {
				rec_no += 1
				if it.is_bstury {
					if err != nil {
						if o.skip_bad {
							fmt_skip_bad_record(&ectx, false, err, src, src, 0, rec_no, use_place = false)
							continue
						}
						_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, no_snippet = no_snip)
						return EXIT_RUNTIME, false, false
					}
					d, berr := rec_loop_build_doc(&it, rec, ro, dalloc)
					if berr != nil {
						eff_berr := fmt_map_tape_budget_err(berr, o, bguard)
						if o.skip_bad && !locked_allocator_exceeded(bguard) {
							fmt_skip_bad_record(&ectx, false, eff_berr, src, src, rinfo.lo, rec_no)
							continue
						}
						_ = report_tape_error(ci_rep, stderr_w, disp, eff_berr, src, sp, false, src, rinfo.lo, no_snippet = no_snip)
						return EXIT_RUNTIME, false, false
					}
					if sc != nil && validate_schema && o.skip_bad {
						rc := check_bytes_schema(o, sc, disp, src, schema_in_sp, rec_no, qw, osink, stderr_w, alloc, src, rinfo.lo, &ectx.errs_shown, &ectx.max_errs_noted, ci_rep = ci_rep, pre_doc = &d)
						if rc != EXIT_OK || (ci_rep != nil && ci_rep.oom) {
							tape.destroy_document(&d)
							if (rc == EXIT_FALSY || rc == EXIT_RUNTIME) && (ci_rep == nil || !ci_rep.oom) {
								if bad_cnt != nil { bad_cnt^ += 1 }
								continue
							}
							return rc if rc != EXIT_OK else EXIT_RUNTIME, false, false
						}
					}
					if _, aerr := append(&docs, d); aerr != nil {
						tape.destroy_document(&d)
						_ = report_format_error(fmt_map_budget_err(tape.Error(aerr), o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip)
						return EXIT_RUNTIME, false, false
					}
					continue
				}
				act, arc := fmt_prepare_framed_record(&ectx, rec, src, rinfo.lo, err, rec_no, flush_osink = false, schema_always = false, validate_when_skip_bad = false)
				if act == .Skip { continue }
				if act == .Fail { return arc, false, false }
				d, berr := engine.build(rec, sp, ro, dalloc)
				if berr != nil {
					eff_berr := fmt_map_tape_budget_err(berr, o, bguard)
					if o.skip_bad && !locked_allocator_exceeded(bguard) {
						fmt_skip_bad_record(&ectx, false, eff_berr, rec, src, rinfo.lo, rec_no)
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
			if len(docs) == 0 && fmt_is_empty_json_concat(o, e, fr, eff_fr) {
				fmt_report_empty_json(ci_rep, stderr_w, disp)
				return EXIT_RUNTIME, false, false
			}
			wtxt: []u8
			wdr: tape.Facts
			werr: engine.Write_Error
			if to_e.family == .Bstury {
				if eff_to_one_doc && docs_written^ >= 1 {
					fmt_refuse_second_doc(o, to_e.name, osink, stderr_w)
					return EXIT_RUNTIME, false, false
				}
				if len(docs) == 0 {
					fmt_report_empty_json(ci_rep, stderr_w, disp)
					return EXIT_RUNTIME, false, false
				}
				wtxt, werr = engine.bstury_write_documents(docs[:], {
					compression       = .Zstd if o.compress == .Zstd else .None,
					compression_level = int(o.compress_level),
					origin_framing    = bstury_origin_framing,
					origin_format_id  = bstury_origin_fmt_id,
					preserve_styles   = true,
					preserve_archive  = true,
					exact_numbers     = true,
				}, dalloc)
				if werr == nil { docs_written^ += 1 }
			} else if to_e.tabular {
				wtxt, wdr, werr = fmt_docs_to_tabular(docs[:], fr, o, to_sp, wopts, dalloc)
			} else if to_e.family == .Sheet && len(docs) == 1 && !is_xml_root {
				if eff_to_one_doc && docs_written^ >= 1 {
					fmt_refuse_second_doc(o, to_e.name, osink, stderr_w)
					return EXIT_RUNTIME, false, false
				}
				wtxt, wdr, werr = engine.write(&docs[0], to_sp, wopts, dalloc)
				if werr == nil { docs_written^ += 1 }
			} else if .Columnar_Buffered_Write in to_e.caps || is_xml_root {
				if eff_to_one_doc && docs_written^ >= 1 {
					fmt_refuse_second_doc(o, to_e.name, osink, stderr_w)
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
							if is_xml_root {
								xbuf: [dynamic]u8
								xbuf.allocator = dalloc
								wdr, werr = engine.write_to(dyn_bytes_writer(&xbuf), &tdoc, to_sp, cwopts, dalloc, runner, schema_desc = col_sc_desc)
								if werr == nil && (len(xbuf) == 0 || xbuf[len(xbuf) - 1] != '\n') {
									if _, aerr := append(&xbuf, '\n'); aerr != nil {
										werr = runtime.Allocator_Error.Out_Of_Memory
									}
								}
								if werr != nil {
									delete(xbuf)
								} else {
									wtxt = xbuf[:]
								}
							} else {
								wtxt, wdr, werr = engine.write(&tdoc, to_sp, cwopts, dalloc, runner, schema_desc = col_sc_desc)
							}
							if werr != nil {
								fcode := report_format_error(fmt_map_budget_err(werr, o, bguard), disp, src, sp, osink, stderr_w, alloc, to_sp = to_sp, ro = ro, ci_rep = ci_rep, no_snippet = no_snip, ref_doc = &tdoc, ref_root = cwopts.node)
								return fcode, false, fcode == EXIT_USAGE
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
				mode: engine.Render_Mode = .Table if o.to_render == .Table else .Markdown
				wtxt, werr = engine.render_docs(docs[:], mode, ropts, dalloc)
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
			return fmt_commit_output(o, p, disp, src, wtxt, to_e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep, iv = &v, ip = {ip_batch, ip_stage}, sc = sc, out_sp = schema_out_sp, out_fr = eff_fr, ro = ro, validate_schema = validate_schema)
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
		ectx.cap_w = &cap_w
		ectx.dst_w = cap_writer(&cap_w)
		ectx.fb_buf = &fb_buf
		ectx.stream_direct = stream_direct
		rec_no := i64(0)
		for rec, rinfo, err in rec_loop_next(&it) {
			rec_no += 1
			if it.is_bstury {
				if err != nil {
					if o.skip_bad {
						fmt_skip_bad_record(&ectx, stream_direct, err, src, src, 0, rec_no, use_place = false)
						continue
					}
					if stream_direct { _ = out_stream_flush(osink) }
					_ = report_tape_error(ci_rep, stderr_w, disp, err, src, sp, no_snippet = no_snip)
					return EXIT_RUNTIME, false, false
				}
				d, berr := rec_loop_build_doc(&it, rec, ro, dalloc)
				if berr != nil {
					eff_berr := fmt_map_tape_budget_err(berr, o, bguard)
					if o.skip_bad && !locked_allocator_exceeded(bguard) {
						fmt_skip_bad_record(&ectx, stream_direct, eff_berr, src, src, rinfo.lo, rec_no)
						continue
					}
					if stream_direct { _ = out_stream_flush(osink) }
					_ = report_tape_error(ci_rep, stderr_w, disp, eff_berr, src, sp, false, src, rinfo.lo, no_snippet = no_snip)
					return EXIT_RUNTIME, false, false
				}
				if sc != nil && validate_schema && o.skip_bad {
					rc := check_bytes_schema(o, sc, disp, src, schema_in_sp, rec_no, qw, osink, stderr_w, alloc, src, rinfo.lo, &ectx.errs_shown, &ectx.max_errs_noted, ci_rep = ci_rep, pre_doc = &d)
					if rc != EXIT_OK || (ci_rep != nil && ci_rep.oom) {
						tape.destroy_document(&d)
						if (rc == EXIT_FALSY || rc == EXIT_RUNTIME) && (ci_rep == nil || !ci_rep.oom) {
							if bad_cnt != nil { bad_cnt^ += 1 }
							continue
						}
						if stream_direct { _ = out_stream_flush(osink) }
						return rc if rc != EXIT_OK else EXIT_RUNTIME, false, false
					}
				}
				ecode, eok, eio := fmt_emit_doc(&ectx, &d, src, rinfo.lo)
				tape.destroy_document(&d)
				if !eok { return ecode, false, eio }
				continue
			}
			act, arc := fmt_prepare_framed_record(&ectx, rec, src, rinfo.lo, err, rec_no, flush_osink = stream_direct, schema_always = false, validate_when_skip_bad = true)
			if act == .Skip { continue }
			if act == .Fail { return arc, false, false }
			ecode, eok, eio := fmt_emit_record(&ectx, rec, src, rinfo.lo)
			if !eok { return ecode, false, eio }
		}
		if it.tail_err != nil {
			if stream_direct { _ = out_stream_flush(osink) }
			if ci_rep != nil { _ = ci_record_tape_error(ci_rep, disp, it.tail_err, src, sp, no_snippet = no_snip) }
			return EXIT_RUNTIME, false, false
		}
		if ectx.rec_emitted == 0 && fmt_is_empty_json_concat(o, e, fr, eff_fr) {
			fmt_report_empty_json(ci_rep, stderr_w, disp)
			return EXIT_RUNTIME, false, false
		}
		if guard_yaml_fmt && ectx.dropped & FMT_YAML_DATA_FACTS != {} {
			fmt_refuse_yaml_data_facts(ci_rep, stderr_w, disp)
			return EXIT_RUNTIME, false, false
		}
		maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, ectx.dropped, to_sp)
		maybe_write_inferred_facts_note(o, ci_rep, stderr_w, disp, sp)
		if stream_direct { return EXIT_OK, false, false }
		return fmt_commit_output(o, p, disp, src, bytes.buffer_to_bytes(&fb_buf), to_e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep, iv = &v, ip = {ip_batch, ip_stage}, sc = sc, out_sp = schema_out_sp, out_fr = eff_fr, ro = ro, validate_schema = validate_schema)
	}

	if sc != nil && validate_schema {
		if chk := check_bytes_schema(o, sc, disp, src, schema_in_sp, 1, nil, osink, stderr_w, alloc, ci_rep = ci_rep, xml_transcoded = v.transcoded); chk != EXIT_OK {
			return chk, false, false
		}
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
	ectx.cap_w = &cap_w
	ectx.dst_w = cap_writer(&cap_w)
	ectx.fb_buf = &buf
	ectx.stream_direct = stream_direct
	is_tabular_records := fmt_need_tabular_records(o, e, to_e)
	if ecode, eok, eio := fmt_emit_record(&ectx, src, nil, 0, suppress_empty_nl = is_tabular_records, is_single_doc = true); !eok {
		return ecode, false, eio
	}
	if guard_yaml_fmt && ectx.dropped & FMT_YAML_DATA_FACTS != {} {
		fmt_refuse_yaml_data_facts(ci_rep, stderr_w, disp)
		return EXIT_RUNTIME, false, false
	}
	if o.in_place && e.family == .Sheet && to_e.family == .Sheet && o.to_render == .None && (ectx.dropped & SHEET_WORKBOOK_EXTRA_FACTS != {}) {
		report_fmt_safety_refusal(ci_rep, stderr_w, disp, "sheet_lossy", "in-place fmt on this spreadsheet would drop styles, merges, hidden content, formulas, tables, defined names, or auto-filters; use `stury edit -i` or write to a new file with `-o`")
		return EXIT_RUNTIME, false, false
	}
	maybe_write_dropped_facts(o, ci_rep, stderr_w, disp, ectx.dropped, to_sp)
	maybe_write_inferred_facts_note(o, ci_rep, stderr_w, disp, sp)
	if stream_direct { return EXIT_OK, false, false }
	return fmt_commit_output(o, p, disp, src, bytes.buffer_to_bytes(&buf), to_e.binary, e.binary || to_e.binary, osink, stderr_w, alloc, dalloc, changed, ci_rep, iv = &v, ip = {ip_batch, ip_stage}, sc = sc, out_sp = schema_out_sp, out_fr = .Single, ro = ro, validate_schema = validate_schema)
}
