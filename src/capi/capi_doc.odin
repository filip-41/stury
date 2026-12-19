package capi

import "base:runtime"
import core_bytes "core:bytes"
import "core:c"
import "core:io"
import "stury:engine"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:stury"

// Document validation, building, inspection, writing, range formatting, and cross-format conversion C ABI entry points.

STURY_BUILD_NO_HEADER          :: u32(1) << 0
STURY_BUILD_ALL_SHEETS         :: u32(1) << 1
STURY_BUILD_SKIP_HIDDEN_ROWS   :: u32(1) << 2
STURY_BUILD_SKIP_HIDDEN_COLS   :: u32(1) << 3
STURY_BUILD_INFER_TYPES        :: u32(1) << 4
STURY_BUILD_SKIP_HIDDEN_SHEETS :: u32(1) << 5

@(private = "file")
KNOWN_BUILD_FLAGS :: STURY_BUILD_NO_HEADER | STURY_BUILD_ALL_SHEETS |
	STURY_BUILD_SKIP_HIDDEN_ROWS | STURY_BUILD_SKIP_HIDDEN_COLS |
	STURY_BUILD_INFER_TYPES | STURY_BUILD_SKIP_HIDDEN_SHEETS

STURY_DUPS_DEFAULT :: u8(0)
STURY_DUPS_LAST    :: u8(1)
STURY_DUPS_FIRST   :: u8(2)
STURY_DUPS_ALL     :: u8(3)
STURY_DUPS_REFUSE  :: u8(4)
STURY_DUPS_GROUP   :: u8(5)

STURY_SHEET_SELECTOR_SHEET        :: i32(0)
STURY_SHEET_SELECTOR_TABLE        :: i32(1)
STURY_SHEET_SELECTOR_RANGE        :: i32(2)
STURY_SHEET_SELECTOR_DEFINED_NAME :: i32(3)

#assert(u8(tape.Duplicates.Default) == STURY_DUPS_DEFAULT && u8(tape.Duplicates.Last) == STURY_DUPS_LAST && u8(tape.Duplicates.First) == STURY_DUPS_FIRST && u8(tape.Duplicates.All) == STURY_DUPS_ALL && u8(tape.Duplicates.Refuse) == STURY_DUPS_REFUSE && u8(tape.Duplicates.Group) == STURY_DUPS_GROUP && len(tape.Duplicates) == 6)
#assert(i32(tape.Sheet_Selector.Sheet) == STURY_SHEET_SELECTOR_SHEET && i32(tape.Sheet_Selector.Table) == STURY_SHEET_SELECTOR_TABLE && i32(tape.Sheet_Selector.Range) == STURY_SHEET_SELECTOR_RANGE && i32(tape.Sheet_Selector.Defined_Name) == STURY_SHEET_SELECTOR_DEFINED_NAME && len(tape.Sheet_Selector) == 4)

Build_Opts :: struct {
	flags:          u32,
	budget:         Budget,
	sheet_selector: i32,
	header_row:     u32,
	csv_delim:      u8,
	dups_policy:    u8,
	sheet_name:     [^]u8,
	sheet_name_len: c.size_t,
}

@(private)
parse_build_opts :: proc(
	opts: ^Build_Opts,
	id: engine.Format_Id,
	scratch_alloc: runtime.Allocator,
) -> (tape_opts: tape.Options, err: Err) {
	tape_opts.scratch = scratch_alloc
	if opts == nil {
		return tape_opts, err_ok()
	}
	if (opts.flags & ~KNOWN_BUILD_FLAGS) != 0 {
		return {}, err_static(.Invalid_Arg, "unknown stury_build_opts_t flags")
	}
	if opts.header_row > u32(max(u16)) {
		return {}, err_static(.Invalid_Arg, "header_row exceeds 65535")
	}
	if opts.dups_policy > STURY_DUPS_GROUP {
		return {}, err_static(.Invalid_Arg, "invalid dups_policy")
	}
	if opts.sheet_selector < STURY_SHEET_SELECTOR_SHEET || opts.sheet_selector > STURY_SHEET_SELECTOR_DEFINED_NAME {
		return {}, err_static(.Invalid_Arg, "invalid sheet_selector")
	}
	dups := tape.Duplicates(opts.dups_policy)
	selector := tape.Sheet_Selector(opts.sheet_selector)
	sheet_str, sheet_ok := c_string(opts.sheet_name, opts.sheet_name_len, allow_null = true)
	if !sheet_ok {
		return {}, err_static(.Invalid_Arg, "invalid sheet_name buffer or length")
	}
	if selector != .Sheet && len(sheet_str) == 0 {
		return {}, err_static(.Invalid_Arg, "non-default sheet_selector requires sheet_name")
	}

	tape_opts.budget = budget_from_c(&opts.budget)
	tape_opts.dups = dups

	no_header := (opts.flags & STURY_BUILD_NO_HEADER) != 0
	all_sheets := (opts.flags & STURY_BUILD_ALL_SHEETS) != 0
	infer_types := (opts.flags & STURY_BUILD_INFER_TYPES) != 0

	sheet_flags: tape.Sheet_Flags
	if (opts.flags & STURY_BUILD_SKIP_HIDDEN_SHEETS) != 0 { sheet_flags += {.Skip_Hidden_Sheets} }
	if (opts.flags & STURY_BUILD_SKIP_HIDDEN_ROWS) != 0   { sheet_flags += {.Skip_Hidden_Rows} }
	if (opts.flags & STURY_BUILD_SKIP_HIDDEN_COLS) != 0   { sheet_flags += {.Skip_Hidden_Cols} }

	fe, _ := engine.entry_of_id(id)
	fam := fe.family
	has_sheet_opts := len(sheet_str) > 0 || opts.header_row > 0 || all_sheets || sheet_flags != {} || selector != .Sheet

	if opts.csv_delim != 0 && fam != .Dsv {
		return {}, err_static(.Invalid_Arg, "csv_delim is only valid for CSV, TSV, or plain DSV")
	}
	if no_header && fam != .Dsv && fam != .Sheet {
		return {}, err_static(.Invalid_Arg, "no_header is only valid for CSV, TSV, plain DSV, XLSX, or ODS")
	}
	if infer_types && fam != .Dsv && fam != .Xml && fam != .Html {
		return {}, err_static(.Invalid_Arg, "infer_types is only valid for CSV, TSV, plain DSV, XML, or HTML")
	}
	if has_sheet_opts && fam != .Sheet {
		return {}, err_static(.Invalid_Arg, "sheet options are only valid for XLSX or ODS")
	}

	#partial switch fam {
	case .Dsv:
		if opts.csv_delim != 0 || no_header || infer_types {
			tape_opts.format = tape.Dsv_Options{
				delimiter = opts.csv_delim,
				no_header = no_header,
				infer     = infer_types,
			}
		}
	case .Sheet:
		if has_sheet_opts || no_header {
			tape_opts.format = tape.Sheet_Options{
				sheet      = sheet_str,
				header_row = u16(opts.header_row),
				no_header  = no_header,
				all_sheets = all_sheets,
				flags      = sheet_flags,
				selector   = selector,
			}
		}
	case .Xml, .Html:
		if infer_types {
			tape_opts.format = tape.Xml_Options{infer = infer_types}
		}
	}
	return tape_opts, err_ok()
}

@(private)
parse_input_and_build_opts :: proc(
	src: [^]u8, n: c.size_t, fmt_id: u32, opts: ^Build_Opts, alloc: runtime.Allocator,
) -> (bytes: []u8, id: engine.Format_Id, tape_opts: tape.Options, err: Err) {
	bytes, id, err = parse_input_and_format(src, n, fmt_id)
	if err.code != .Ok { return }
	tape_opts, err = parse_build_opts(opts, id, alloc)
	return
}

STURY_WRITE_TAB         :: u32(1) << 0
STURY_WRITE_SORT_KEYS   :: u32(1) << 1
STURY_WRITE_ASCII       :: u32(1) << 2
STURY_WRITE_NO_HEADER   :: u32(1) << 3
STURY_WRITE_CRLF        :: u32(1) << 4
STURY_WRITE_ALLOW_MIXED :: u32(1) << 5

@(private = "file")
KNOWN_WRITE_FLAGS :: STURY_WRITE_TAB | STURY_WRITE_SORT_KEYS | STURY_WRITE_ASCII |
	STURY_WRITE_NO_HEADER | STURY_WRITE_CRLF | STURY_WRITE_ALLOW_MIXED

STURY_FRAMING_NONE  :: u8(0)
STURY_FRAMING_LINES :: u8(1)
STURY_FRAMING_SEQ   :: u8(2)

STURY_YAML_CORE     :: u8(0)
STURY_YAML_JSON     :: u8(1)
STURY_YAML_FAILSAFE :: u8(2)
STURY_YAML_1_1      :: u8(3)

#assert(u8(ops_write.Record_Framing.None) == STURY_FRAMING_NONE && u8(ops_write.Record_Framing.Lines) == STURY_FRAMING_LINES && u8(ops_write.Record_Framing.Seq) == STURY_FRAMING_SEQ && len(ops_write.Record_Framing) == 3)
#assert(u8(tape.Yaml_Dialect.Core) == STURY_YAML_CORE && u8(tape.Yaml_Dialect.Json) == STURY_YAML_JSON && u8(tape.Yaml_Dialect.Failsafe) == STURY_YAML_FAILSAFE && u8(tape.Yaml_Dialect.Yaml_1_1) == STURY_YAML_1_1 && len(tape.Yaml_Dialect) == 4)

Write_Opts :: struct {
	flags:          u32,
	indent:         u8,
	framing:        u8,
	delim:          u8,
	yaml_dialect:   u8,
	xml_root:       [^]u8,
	xml_root_len:   c.size_t,
	sheet_name:     [^]u8,
	sheet_name_len: c.size_t,
}

@(private)
err_from_write :: proc(a: ^Arena, e: ops_write.Error, doc: ^tape.Document = nil, to: engine.Spec = nil) -> Err {
	switch v in e {
	case ops_write.Refused:
		msg := engine.write_refusal_message(v, doc, to)
		return {code = .Unspellable, at = tape.NO_BYTE, message = arena_cstring(a, msg, "target format cannot spell value")}
	case runtime.Allocator_Error:
		return err_static(.No_Memory, "out of memory")
	case tape.Bad_Option:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, v.option, "invalid write option")}
	case io.Error:
	}
	return err_static(.Unspellable, "write error")
}

@(private = "file")
parse_write_opts :: proc(
	opts: ^Write_Opts,
	to_id: engine.Format_Id,
) -> (wopts: ops_write.Options, err: Err) {
	if opts == nil {
		return {}, err_ok()
	}
	if (opts.flags & ~KNOWN_WRITE_FLAGS) != 0 {
		return {}, err_static(.Invalid_Arg, "unknown stury_write_opts_t flags")
	}
	if opts.framing > STURY_FRAMING_SEQ {
		return {}, err_static(.Invalid_Arg, "invalid framing")
	}
	if opts.yaml_dialect > STURY_YAML_1_1 {
		return {}, err_static(.Invalid_Arg, "invalid yaml_dialect")
	}
	xml_root, xml_ok := c_string(opts.xml_root, opts.xml_root_len, allow_null = true)
	if !xml_ok {
		return {}, err_static(.Invalid_Arg, "invalid xml_root buffer or length")
	}
	sheet_name, sheet_ok := c_string(opts.sheet_name, opts.sheet_name_len, allow_null = true)
	if !sheet_ok {
		return {}, err_static(.Invalid_Arg, "invalid sheet_name buffer or length")
	}

	tab := (opts.flags & STURY_WRITE_TAB) != 0
	sort_keys := (opts.flags & STURY_WRITE_SORT_KEYS) != 0
	ascii := (opts.flags & STURY_WRITE_ASCII) != 0
	no_header := (opts.flags & STURY_WRITE_NO_HEADER) != 0
	crlf := (opts.flags & STURY_WRITE_CRLF) != 0
	allow_mixed := (opts.flags & STURY_WRITE_ALLOW_MIXED) != 0

	fe, _ := engine.entry_of_id(to_id)
	fam := fe.family

	if opts.delim != 0 && fam != .Dsv {
		return {}, err_static(.Invalid_Arg, "delim is only valid for CSV, TSV, or plain DSV")
	}
	if crlf && fam != .Dsv {
		return {}, err_static(.Invalid_Arg, "crlf is only valid for CSV, TSV, or plain DSV")
	}
	if no_header && fam != .Dsv && fam != .Sheet {
		return {}, err_static(.Invalid_Arg, "no_header is only valid for CSV, TSV, plain DSV, XLSX, or ODS")
	}
	if (len(xml_root) > 0 || allow_mixed) && fam != .Xml {
		return {}, err_static(.Invalid_Arg, "XML options are only valid for XML")
	}
	if opts.yaml_dialect != STURY_YAML_CORE && fam != .Yaml {
		return {}, err_static(.Invalid_Arg, "yaml_dialect is only valid for YAML")
	}
	if len(sheet_name) > 0 && fam != .Sheet {
		return {}, err_static(.Invalid_Arg, "sheet_name is only valid for XLSX or ODS")
	}
	if opts.framing != STURY_FRAMING_NONE && fam != .Json {
		return {}, err_static(.Invalid_Arg, "framing is only valid for JSON, JSONC, or JSON5")
	}
	if opts.framing == STURY_FRAMING_LINES && (opts.indent != 0 || tab) {
		return {}, err_static(.Invalid_Arg, "NDJSON framing requires compact output (indent=0 and !STURY_WRITE_TAB)")
	}

	framing := ops_write.Record_Framing(opts.framing)
	yaml_dialect := tape.Yaml_Dialect(opts.yaml_dialect)

	wopts = ops_write.Options{
		indent    = opts.indent,
		tab       = tab,
		sort_keys = sort_keys,
		ascii     = ascii,
		framing   = framing,
	}
	if fam == .Dsv && (opts.delim != 0 || no_header || crlf) {
		wopts.format = tape.Dsv_Options{
			delimiter = opts.delim,
			no_header = no_header,
			crlf      = crlf,
		}
	} else if fam == .Xml && (len(xml_root) > 0 || allow_mixed) {
		wopts.format = tape.Xml_Options{
			root        = xml_root,
			allow_mixed = allow_mixed,
		}
	} else if fam == .Yaml && yaml_dialect != .Core {
		wopts.format = tape.Yaml_Options{
			dialect = yaml_dialect,
		}
	} else if fam == .Sheet && (len(sheet_name) > 0 || no_header) {
		wopts.format = tape.Sheet_Options{
			sheet     = sheet_name,
			no_header = no_header,
		}
	}
	return wopts, err_ok()
}

@(private = "file")
write_doc_to_arena :: proc(
	a: ^Arena,
	doc: ^tape.Document,
	to_id: engine.Format_Id,
	wopts: ops_write.Options,
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
	heap_alloc: runtime.Allocator,
) -> Err {
	fe, _ := engine.entry_of_id(to_id)
	spec := fe.spec

	if fe.family == .Json && (wopts.framing == .Lines || wopts.framing == .Seq) && len(doc.nodes) > 0 && doc.nodes[tape.ROOT].kind == .Array {
		buf: core_bytes.Buffer
		core_bytes.buffer_init_allocator(&buf, 0, 256, heap_alloc)
		defer core_bytes.buffer_destroy(&buf)
		drop, werr := engine.write_json_array_records_to(core_bytes.buffer_to_stream(&buf), doc, spec, wopts, heap_alloc)
		if werr != nil {
			return err_from_write(a, werr, doc, spec)
		}
		return finish_arena_out(a, core_bytes.buffer_to_bytes(&buf), drop, out, out_len, dropped)
	}
	text, drop, werr := engine.write(doc, spec, wopts, heap_alloc)
	if werr != nil {
		return err_from_write(a, werr, doc, spec)
	}
	defer delete(text, heap_alloc)
	return finish_arena_out(a, text, drop, out, out_len, dropped)
}

@(export)
stury_validate :: proc "c" (a: ^Arena, src: [^]u8, n: c.size_t, fmt_id: u32, opts: ^Build_Opts) -> Err {
	context = runtime.default_context()
	heap_alloc := runtime.default_allocator()
	bytes, id, tape_opts, perr := parse_input_and_build_opts(src, n, fmt_id, opts, heap_alloc)
	if perr.code != .Ok { return perr }
	if rerr := stury.validate(bytes, engine.spec_of_id(id), tape_opts, heap_alloc); rerr != nil {
		return err_from_tape(a, rerr, bytes, id)
	}
	return err_ok()
}

@(export)
stury_build :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	opts: ^Build_Opts,
	out_doc: ^^tape.Document,
) -> Err {
	context = runtime.default_context()
	if out_doc == nil {
		return err_static(.Invalid_Arg, "null output document pointer")
	}
	out_doc^ = nil
	heap_alloc := runtime.default_allocator()
	bytes, id, tape_opts, perr := parse_input_and_build_opts(src, n, fmt_id, opts, heap_alloc)
	if perr.code != .Ok { return perr }
	doc, rerr := stury.build(bytes, engine.spec_of_id(id), tape_opts, heap_alloc)
	if rerr != nil {
		return err_from_tape(a, rerr, bytes, id)
	}
	doc_ptr, aerr := new(tape.Document, heap_alloc)
	if aerr != nil || doc_ptr == nil {
		tape.destroy_document(&doc)
		return err_static(.No_Memory, "out of memory")
	}
	doc_ptr^ = doc
	out_doc^ = doc_ptr
	return err_ok()
}

@(export)
stury_doc_free :: proc "c" (doc: ^tape.Document) {
	if doc == nil {
		return
	}
	context = runtime.default_context()
	tape.destroy_document(doc)
	free(doc, runtime.default_allocator())
}

@(export)
stury_doc_facts :: proc "c" (doc: ^tape.Document) -> u32 {
	if doc == nil {
		return 0
	}
	return transmute(u32)doc.present
}

@(export)
stury_doc_node_count :: proc "c" (doc: ^tape.Document) -> c.size_t {
	if doc == nil {
		return 0
	}
	return c.size_t(len(doc.nodes))
}

@(export)
stury_write :: proc "c" (
	a: ^Arena,
	doc: ^tape.Document,
	to: u32,
	opts: ^Write_Opts,
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, dropped); perr.code != .Ok {
		return perr
	}
	if doc == nil {
		return err_static(.Invalid_Arg, "null document")
	}
	id, fmt_ok := format_id_from_c(to)
	if !fmt_ok {
		return err_static(.Invalid_Arg, "unknown target format id")
	}
	wopts, oerr := parse_write_opts(opts, id)
	if oerr.code != .Ok {
		return oerr
	}
	return write_doc_to_arena(a, doc, id, wopts, out, out_len, dropped, runtime.default_allocator())
}

@(export)
stury_fmt_range :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	start_line: u32,
	start_col: u32,
	end_line: u32,
	end_col: u32,
	opts: ^Write_Opts,
	build_opts: ^Build_Opts,
	out: ^[^]u8,
	out_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, nil); perr.code != .Ok {
		return perr
	}
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	rng := engine.Range_Spec{
		start_line = start_line,
		start_col  = start_col,
		end_line   = end_line,
		end_col    = end_col,
	}
	heap_alloc := runtime.default_allocator()
	ro: tape.Options
	if build_opts != nil {
		berr: Err
		ro, berr = parse_build_opts(build_opts, id, heap_alloc)
		if berr.code != .Ok { return berr }
	} else {
		ro = {scratch = heap_alloc}
	}
	wopts := ops_write.Options{indent = 2}
	if opts != nil {
		oerr: Err
		wopts, oerr = parse_write_opts(opts, id)
		if oerr.code != .Ok { return oerr }
	}
	res, _, rerr, ferr := engine.format_range(bytes, engine.spec_of_id(id), rng, ro, wopts, heap_alloc)
	switch rerr {
	case .None:
	case .Invalid_Range:
		return err_static(.Invalid_Arg, "invalid line:col range (expected 1-based start <= end)")
	case .Out_Of_Range:
		return err_static(.Invalid_Arg, "line:col range is out of bounds for input")
	case .Unsupported_Format:
		return err_static(.Unsupported, "range formatting is not supported for this format")
	}
	if ferr != nil {
		switch fe in ferr {
		case tape.Error:
			return err_from_tape(a, fe, bytes, id)
		case ops_write.Error:
			return err_from_write(a, fe, nil, engine.spec_of_id(id))
		}
		return err_static(.Unspellable, "range formatting failed")
	}
	defer delete(res, heap_alloc)
	return finish_arena_out(a, res, {}, out, out_len, nil)
}

@(export)
stury_inspect :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	opts: ^Build_Opts,
	out_json: ^[^]u8,
	out_json_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_json_len, nil); perr.code != .Ok {
		return perr
	}
	heap_alloc := runtime.default_allocator()
	bytes, id, ro, oerr := parse_input_and_build_opts(src, n, fmt_id, opts, heap_alloc)
	if oerr.code != .Ok { return oerr }
	spec := engine.spec_of_id(id)
	eff_src, _, owned_src, derr := engine.maybe_decompress(bytes, spec, engine.decompress_opts_for_budget(ro.budget), heap_alloc)
	if derr != .None {
		return err_from_decompress(derr, "decompression limit exceeded", "unsupported compression", "invalid compressed input")
	}
	defer if owned_src { delete(eff_src, heap_alloc) }

	json_bytes, ierr := engine.inspect_to_json(eff_src, spec, ro, "", heap_alloc)
	if ierr != nil {
		return err_from_tape(a, ierr, eff_src, id, decompressed = true)
	}
	defer delete(json_bytes, heap_alloc)
	return finish_arena_out(a, json_bytes, {}, out_json, out_json_len, nil)
}
