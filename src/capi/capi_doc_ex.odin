package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:stury"

// Extended build options and metadata inspection (`stury_inspect`).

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

Build_Opts :: struct {
	struct_size:    u32,
	flags:          u32,
	budget:         Budget,
	sheet_selector: i32,
	header_row:     u32,
	csv_delim:      u8,
	dups_policy:    u8,
	_reserved:      [6]u8,
	sheet_name:     [^]u8,
	sheet_name_len: c.size_t,
}

when size_of(rawptr) == 8 {
	#assert(size_of(Build_Opts) == 72)
	#assert(offset_of(Build_Opts, struct_size) == 0)
	#assert(offset_of(Build_Opts, flags) == 4)
	#assert(offset_of(Build_Opts, budget) == 8)
	#assert(offset_of(Build_Opts, sheet_selector) == 40)
	#assert(offset_of(Build_Opts, header_row) == 44)
	#assert(offset_of(Build_Opts, csv_delim) == 48)
	#assert(offset_of(Build_Opts, dups_policy) == 49)
	#assert(offset_of(Build_Opts, sheet_name) == 56)
	#assert(offset_of(Build_Opts, sheet_name_len) == 64)
}

// ---- Shared JSON helpers specific to CAPI (base `jb_*` live in `engine`)

@(private)
jb_steps :: proc(b: ^[dynamic]u8, steps: []tape.Step) -> runtime.Allocator_Error {
	engine.jb_byte(b, '[') or_return
	for s, i in steps {
		if i > 0 { engine.jb_byte(b, ',') or_return }
		#partial switch v in s {
		case tape.Name:  engine.jb_json_string(b, string(v)) or_return
		case tape.Index: engine.jb_i64(b, i64(v)) or_return
		case tape.All:   engine.jb_json_string(b, "*") or_return
		case:            engine.jb_str(b, "null") or_return
		}
	}
	return engine.jb_byte(b, ']')
}

// Appends an RFC 6901 JSON Pointer escaped segment (`~` -> `~0`, `/` -> `~1`) using `spell.token_escape`.
@(private)
jb_rfc6901_segment :: proc(dst: ^[dynamic]u8, seg: string) -> runtime.Allocator_Error {
	if len(seg) == 0 { return nil }
	esc_len := spell.token_escaped_len(seg)
	old_len := len(dst)
	resize(dst, old_len + esc_len) or_return
	_ = spell.token_escape(dst[old_len:], seg)
	return nil
}

// ---- Build options conversion

@(private)
Parsed_Build_Opts :: struct {
	tape_opts:  tape.Options,
	dsv_opts:   tape.Dsv_Options,
	sheet_opts: tape.Sheet_Options,
	xml_opts:   tape.Xml_Options,
}

@(private)
dups_from_c :: proc "contextless" (v: u8) -> (d: tape.Duplicates, ok: bool) {
	switch v {
	case STURY_DUPS_DEFAULT: return .Default, true
	case STURY_DUPS_LAST:    return .Last, true
	case STURY_DUPS_FIRST:   return .First, true
	case STURY_DUPS_ALL:     return .All, true
	case STURY_DUPS_REFUSE:  return .Refuse, true
	case STURY_DUPS_GROUP:   return .Group, true
	}
	return .Default, false
}

@(private)
sheet_selector_from_c :: proc "contextless" (v: i32) -> (s: tape.Sheet_Selector, ok: bool) {
	switch v {
	case STURY_SHEET_SELECTOR_SHEET:        return .Sheet, true
	case STURY_SHEET_SELECTOR_TABLE:        return .Table, true
	case STURY_SHEET_SELECTOR_RANGE:        return .Range, true
	case STURY_SHEET_SELECTOR_DEFINED_NAME: return .Defined_Name, true
	}
	return .Sheet, false
}

@(private)
parse_build_opts :: proc(
	opts: ^Build_Opts,
	id: engine.Format_Id,
	scratch_alloc: runtime.Allocator,
	out: ^Parsed_Build_Opts,
) -> Err {
	out^ = {}
	out.tape_opts.scratch = scratch_alloc
	if opts == nil {
		return err_ok()
	}
	if opts.struct_size != 0 && opts.struct_size != u32(size_of(Build_Opts)) {
		return err_static(.Invalid_Arg, "invalid stury_build_opts_t struct_size")
	}
	if opts.flags & ~KNOWN_BUILD_FLAGS != 0 {
		return err_static(.Invalid_Arg, "unknown stury_build_opts_t flags")
	}
	for rb in opts._reserved {
		if rb != 0 {
			return err_static(.Invalid_Arg, "non-zero reserved bytes in stury_build_opts_t")
		}
	}
	if opts.header_row > u32(max(u16)) {
		return err_static(.Invalid_Arg, "header_row exceeds 65535")
	}
	dups, dups_ok := dups_from_c(opts.dups_policy)
	if !dups_ok {
		return err_static(.Invalid_Arg, "invalid dups_policy")
	}
	selector, sel_ok := sheet_selector_from_c(opts.sheet_selector)
	if !sel_ok {
		return err_static(.Invalid_Arg, "invalid sheet_selector")
	}
	sheet_str, sheet_ok := c_string(opts.sheet_name, opts.sheet_name_len)
	if !sheet_ok {
		return err_static(.Invalid_Arg, "invalid sheet_name buffer or length")
	}
	if selector != .Sheet && len(sheet_str) == 0 {
		return err_static(.Invalid_Arg, "non-default sheet_selector requires sheet_name")
	}

	out.tape_opts.budget = budget_from_c(&opts.budget)
	out.tape_opts.dups = dups

	no_header := (opts.flags & STURY_BUILD_NO_HEADER) != 0
	all_sheets := (opts.flags & STURY_BUILD_ALL_SHEETS) != 0
	infer_types := (opts.flags & STURY_BUILD_INFER_TYPES) != 0

	sheet_flags: tape.Sheet_Flags
	if (opts.flags & STURY_BUILD_SKIP_HIDDEN_SHEETS) != 0 { sheet_flags += {.Skip_Hidden_Sheets} }
	if (opts.flags & STURY_BUILD_SKIP_HIDDEN_ROWS) != 0   { sheet_flags += {.Skip_Hidden_Rows} }
	if (opts.flags & STURY_BUILD_SKIP_HIDDEN_COLS) != 0   { sheet_flags += {.Skip_Hidden_Cols} }

	#partial switch id {
	case .Csv, .Tsv, .Plain:
		if opts.csv_delim != 0 || no_header || infer_types {
			out.dsv_opts = {
				delimiter = opts.csv_delim,
				no_header = no_header,
				infer     = infer_types,
			}
			out.tape_opts.format = out.dsv_opts
		}
	case .Xlsx, .Ods:
		if len(sheet_str) > 0 || opts.header_row > 0 || no_header || all_sheets || sheet_flags != {} || selector != .Sheet {
			out.sheet_opts = {
				sheet      = sheet_str,
				header_row = u16(opts.header_row),
				no_header  = no_header,
				all_sheets = all_sheets,
				flags      = sheet_flags,
				selector   = selector,
			}
			out.tape_opts.format = out.sheet_opts
		}
	case .Xml, .Html, .Html_Fragment:
		if infer_types {
			out.xml_opts = {infer = infer_types}
			out.tape_opts.format = out.xml_opts
		}
	}
	return err_ok()
}

// ---- stury_inspect

@(export)
stury_inspect :: proc "c" (
	a: ^Arena,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	budget: ^Budget,
	out_json: ^[^]u8,
	out_json_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_json_len, nil); perr.code != .Ok {
		return perr
	}
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	heap_alloc := runtime.default_allocator()
	spec := engine.spec_of_id(id)
	eff_budget := budget_from_c(budget)
	eff_src, _, owned_src, derr := engine.maybe_decompress(bytes, spec, {max_output = engine.decompress_limit(eff_budget)}, heap_alloc)
	if derr != .None {
		switch derr {
		case .None:
		case .Limit_Exceeded: return err_static(.Budget, "decompression limit exceeded")
		case .Out_Of_Memory:  return err_static(.No_Memory, "out of memory")
		case .Unsupported:    return err_static(.Unsupported, "unsupported compression")
		case .Invalid:        return err_static(.Syntax, "invalid compressed input")
		}
	}
	defer if owned_src { delete(eff_src, heap_alloc) }

	ro := tape.Options{budget = eff_budget, scratch = heap_alloc}
	json_bytes, ierr := engine.inspect_to_json(eff_src, spec, ro, "", heap_alloc, allow_generic = true)
	if ierr == nil {
		defer delete(json_bytes, heap_alloc)
		return finish_arena_out(a, json_bytes, {}, out_json, out_json_len, nil)
	}
	if terr, ok := ierr.(tape.Error); ok {
		return err_from_tape(a, terr, eff_src, engine.format_handle_of_id(id))
	}
	return err_static(.Unsupported, "inspect failed")
}

// ---- stury_build_ex

@(export)
stury_build_ex :: proc "c" (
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
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	heap_alloc := runtime.default_allocator()
	parsed: Parsed_Build_Opts
	if oerr := parse_build_opts(opts, id, heap_alloc, &parsed); oerr.code != .Ok {
		return oerr
	}
	doc, rerr := stury.build(bytes, engine.spec_of_id(id), parsed.tape_opts, heap_alloc)
	if rerr != nil {
		return err_from_tape(a, rerr, tape_error_src(bytes, id), engine.format_handle_of_id(id))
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
