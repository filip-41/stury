package capi

import "base:runtime"
import core_bytes "core:bytes"
import "core:c"
import "core:io"
import "stury:engine"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"
import "stury:stury"

// Document validation, building, inspection, writing, and cross-format conversion C ABI entry points.

STURY_WRITE_TAB         :: u32(1) << 0
STURY_WRITE_SORT_KEYS   :: u32(1) << 1
STURY_WRITE_ASCII       :: u32(1) << 2
STURY_WRITE_NO_HEADER   :: u32(1) << 3
STURY_WRITE_CRLF        :: u32(1) << 4
STURY_WRITE_GROW_HEADER :: u32(1) << 5
STURY_WRITE_ALLOW_MIXED :: u32(1) << 6

@(private = "file")
KNOWN_WRITE_FLAGS :: STURY_WRITE_TAB | STURY_WRITE_SORT_KEYS | STURY_WRITE_ASCII |
	STURY_WRITE_NO_HEADER | STURY_WRITE_CRLF | STURY_WRITE_GROW_HEADER | STURY_WRITE_ALLOW_MIXED

STURY_FRAMING_NONE  :: u8(0)
STURY_FRAMING_LINES :: u8(1)
STURY_FRAMING_SEQ   :: u8(2)

STURY_YAML_CORE     :: u8(0)
STURY_YAML_JSON     :: u8(1)
STURY_YAML_FAILSAFE :: u8(2)
STURY_YAML_1_1      :: u8(3)

Write_Opts :: struct {
	struct_size:    u32,
	flags:          u32,
	indent:         u8,
	framing:        u8,
	delim:          u8,
	yaml_dialect:   u8,
	_reserved:      [4]u8,
	xml_root:       [^]u8,
	xml_root_len:   c.size_t,
	sheet_name:     [^]u8,
	sheet_name_len: c.size_t,
}

when size_of(rawptr) == 8 {
	#assert(size_of(Write_Opts) == 48)
	#assert(offset_of(Write_Opts, struct_size) == 0)
	#assert(offset_of(Write_Opts, flags) == 4)
	#assert(offset_of(Write_Opts, indent) == 8)
	#assert(offset_of(Write_Opts, framing) == 9)
	#assert(offset_of(Write_Opts, delim) == 10)
	#assert(offset_of(Write_Opts, yaml_dialect) == 11)
	#assert(offset_of(Write_Opts, _reserved) == 12)
	#assert(offset_of(Write_Opts, xml_root) == 16)
	#assert(offset_of(Write_Opts, xml_root_len) == 24)
	#assert(offset_of(Write_Opts, sheet_name) == 32)
	#assert(offset_of(Write_Opts, sheet_name_len) == 40)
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
		return err_static(.Unspellable, "write error")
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
	if opts.struct_size != 0 && opts.struct_size != u32(size_of(Write_Opts)) {
		return {}, err_static(.Invalid_Arg, "invalid stury_write_opts_t struct_size")
	}
	if opts.flags & ~KNOWN_WRITE_FLAGS != 0 {
		return {}, err_static(.Invalid_Arg, "unknown stury_write_opts_t flags")
	}
	for rb in opts._reserved {
		if rb != 0 {
			return {}, err_static(.Invalid_Arg, "non-zero reserved bytes in stury_write_opts_t")
		}
	}
	if opts.framing > STURY_FRAMING_SEQ {
		return {}, err_static(.Invalid_Arg, "invalid framing")
	}
	if opts.yaml_dialect > STURY_YAML_1_1 {
		return {}, err_static(.Invalid_Arg, "invalid yaml_dialect")
	}
	xml_root, xml_ok := c_string(opts.xml_root, opts.xml_root_len)
	if !xml_ok {
		return {}, err_static(.Invalid_Arg, "invalid xml_root buffer or length")
	}
	sheet_name, sheet_ok := c_string(opts.sheet_name, opts.sheet_name_len)
	if !sheet_ok {
		return {}, err_static(.Invalid_Arg, "invalid sheet_name buffer or length")
	}

	tab := (opts.flags & STURY_WRITE_TAB) != 0
	sort_keys := (opts.flags & STURY_WRITE_SORT_KEYS) != 0
	ascii := (opts.flags & STURY_WRITE_ASCII) != 0
	no_header := (opts.flags & STURY_WRITE_NO_HEADER) != 0
	crlf := (opts.flags & STURY_WRITE_CRLF) != 0
	grow_header := (opts.flags & STURY_WRITE_GROW_HEADER) != 0
	allow_mixed := (opts.flags & STURY_WRITE_ALLOW_MIXED) != 0

	is_json := to_id == .Json || to_id == .Jsonc || to_id == .Json5
	is_dsv := to_id == .Csv || to_id == .Tsv || to_id == .Plain
	is_xml := to_id == .Xml
	is_yaml := to_id == .Yaml || to_id == .Yaml_Merge
	is_sheet := to_id == .Xlsx || to_id == .Ods

	if opts.delim != 0 && !is_dsv {
		return {}, err_static(.Invalid_Arg, "delim is only valid for CSV, TSV, or plain DSV")
	}
	if crlf && !is_dsv {
		return {}, err_static(.Invalid_Arg, "crlf is only valid for CSV, TSV, or plain DSV")
	}
	if grow_header && !is_dsv {
		return {}, err_static(.Invalid_Arg, "grow_header is only valid for CSV, TSV, or plain DSV")
	}
	if no_header && !is_dsv && !is_sheet {
		return {}, err_static(.Invalid_Arg, "no_header is only valid for CSV, TSV, plain DSV, XLSX, or ODS")
	}
	if (len(xml_root) > 0 || allow_mixed) && !is_xml {
		return {}, err_static(.Invalid_Arg, "XML options are only valid for XML")
	}
	if opts.yaml_dialect != STURY_YAML_CORE && !is_yaml {
		return {}, err_static(.Invalid_Arg, "yaml_dialect is only valid for YAML")
	}
	if len(sheet_name) > 0 && !is_sheet {
		return {}, err_static(.Invalid_Arg, "sheet_name is only valid for XLSX or ODS")
	}
	if opts.framing != STURY_FRAMING_NONE && !is_json {
		return {}, err_static(.Invalid_Arg, "framing is only valid for JSON, JSONC, or JSON5")
	}
	if opts.framing == STURY_FRAMING_LINES && (opts.indent != 0 || tab) {
		return {}, err_static(.Invalid_Arg, "NDJSON framing requires compact output (indent=0 and !STURY_WRITE_TAB)")
	}

	framing: ops_write.Record_Framing
	switch opts.framing {
	case STURY_FRAMING_NONE:  framing = .None
	case STURY_FRAMING_LINES: framing = .Lines
	case STURY_FRAMING_SEQ:   framing = .Seq
	case: return {}, err_static(.Invalid_Arg, "invalid framing")
	}
	yaml_dialect: tape.Yaml_Dialect
	switch opts.yaml_dialect {
	case STURY_YAML_CORE:     yaml_dialect = .Core
	case STURY_YAML_JSON:     yaml_dialect = .Json
	case STURY_YAML_FAILSAFE: yaml_dialect = .Failsafe
	case STURY_YAML_1_1:      yaml_dialect = .Yaml_1_1
	case: return {}, err_static(.Invalid_Arg, "invalid yaml_dialect")
	}

	wopts = ops_write.Options{
		indent      = opts.indent,
		tab         = tab,
		sort_keys   = sort_keys,
		ascii       = ascii,
		framing     = framing,
		grow_header = grow_header,
	}
	if is_dsv && (opts.delim != 0 || no_header || crlf) {
		wopts.format = tape.Dsv_Options{
			delimiter = opts.delim,
			no_header = no_header,
			crlf      = crlf,
		}
	} else if is_xml && (len(xml_root) > 0 || allow_mixed) {
		wopts.format = tape.Xml_Options{
			root        = xml_root,
			allow_mixed = allow_mixed,
		}
	} else if is_yaml && yaml_dialect != .Core {
		wopts.format = tape.Yaml_Options{
			dialect = yaml_dialect,
		}
	} else if is_sheet && (len(sheet_name) > 0 || no_header) {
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
	spec := engine.spec_of_id(to_id)
	is_json := to_id == .Json || to_id == .Jsonc || to_id == .Json5
	is_dsv := to_id == .Csv || to_id == .Tsv || to_id == .Plain

	if is_json && (wopts.framing == .Lines || wopts.framing == .Seq) && len(doc.nodes) > 0 && doc.nodes[0].kind == .Array {
		buf: core_bytes.Buffer
		core_bytes.buffer_init_allocator(&buf, 0, 256, heap_alloc)
		defer core_bytes.buffer_destroy(&buf)
		drop, werr := engine.write_json_array_records_to(core_bytes.buffer_to_stream(&buf), doc, spec, wopts, heap_alloc)
		if werr != nil {
			return err_from_write(a, werr, doc, spec)
		}
		return finish_arena_out(a, core_bytes.buffer_to_bytes(&buf), drop, out, out_len, dropped)
	}
	eff_opts := wopts
	if is_dsv {
		// `dsv.write` computes the full key union across all rows of a built document directly.
		eff_opts.grow_header = false
	}

	text, drop, werr := engine.write(doc, spec, eff_opts, heap_alloc)
	if werr != nil {
		return err_from_write(a, werr, doc, spec)
	}
	defer delete(text, heap_alloc)
	return finish_arena_out(a, text, drop, out, out_len, dropped)
}

@(export)
stury_validate :: proc "c" (a: ^Arena, src: [^]u8, n: c.size_t, fmt_id: u32, budget: ^Budget) -> Err {
	context = runtime.default_context()
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	heap_alloc := runtime.default_allocator()
	opts := tape.Options{budget = budget_from_c(budget), scratch = heap_alloc}
	if rerr := stury.validate(bytes, engine.spec_of_id(id), opts, heap_alloc); rerr != nil {
		return err_from_tape(a, rerr, tape_error_src(bytes, id), engine.format_handle_of_id(id))
	}
	return err_ok()
}

@(export)
stury_build :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	budget: ^Budget,
	out: ^^tape.Document,
) -> Err {
	if budget != nil {
		bopts := Build_Opts{struct_size = u32(size_of(Build_Opts)), budget = budget^}
		return stury_build_ex(a, src, n, fmt_id, &bopts, out)
	}
	return stury_build_ex(a, src, n, fmt_id, nil, out)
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
	return facts_to_u32(doc.present)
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
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
) -> Err {
	return stury_write_ex(a, doc, to, nil, out, out_len, dropped)
}

@(export)
stury_write_ex :: proc "c" (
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
stury_convert :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	from: u32,
	to: u32,
	budget: ^Budget,
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, dropped); perr.code != .Ok {
		return perr
	}
	bytes, ok := c_bytes(src, n)
	if !ok {
		return err_static(.Invalid_Arg, "invalid input buffer or length")
	}
	from_id, from_ok := format_id_from_c(from)
	if !from_ok {
		return err_static(.Invalid_Arg, "unknown source format id")
	}
	to_id, to_ok := format_id_from_c(to)
	if !to_ok {
		return err_static(.Invalid_Arg, "unknown target format id")
	}
	heap_alloc := runtime.default_allocator()
	doc, rerr := stury.build(bytes, engine.spec_of_id(from_id), {budget = budget_from_c(budget), scratch = heap_alloc}, heap_alloc)
	if rerr != nil {
		return err_from_tape(a, rerr, tape_error_src(bytes, from_id), engine.format_handle_of_id(from_id))
	}
	defer tape.destroy_document(&doc)

	return write_doc_to_arena(a, &doc, to_id, {}, out, out_len, dropped, heap_alloc)
}

Fmt_Opts :: struct {
	indent:    u8,
	compact:   bool,
	tab:       bool,
	sort_keys: bool,
	ascii:     bool,
	budget:    Budget,
}

#assert(offset_of(Fmt_Opts, indent) == 0)
#assert(offset_of(Fmt_Opts, compact) == 1)
#assert(offset_of(Fmt_Opts, tab) == 2)
#assert(offset_of(Fmt_Opts, sort_keys) == 3)
#assert(offset_of(Fmt_Opts, ascii) == 4)
when size_of(rawptr) == 8 {
	#assert(size_of(Fmt_Opts) == 40)
	#assert(offset_of(Fmt_Opts, budget) == 8)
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
	opts: ^Fmt_Opts,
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
	ro := tape.Options{scratch = heap_alloc}
	wopts := ops_write.Options{indent = 2}
	if opts != nil {
		ro.budget = budget_from_c(&opts.budget)
		if opts.compact {
			wopts.indent = 0
			wopts.tab = false
		} else if opts.tab {
			wopts.tab = true
			wopts.indent = 1
		} else if opts.indent > 0 {
			wopts.indent = opts.indent
		}
		wopts.sort_keys = opts.sort_keys
		wopts.ascii = opts.ascii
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
			return err_from_tape(a, fe, tape_error_src(bytes, id), engine.format_handle_of_id(id))
		case ops_write.Error:
			return err_from_write(a, fe, nil, engine.spec_of_id(id))
		}
		return err_static(.Unspellable, "range formatting failed")
	}
	defer delete(res, heap_alloc)
	return finish_arena_out(a, res, {}, out, out_len, nil)
}
