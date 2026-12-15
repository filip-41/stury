package capi

import "base:runtime"
import "core:c"
import "core:strings"
import "core:unicode/utf8"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Extended build options, metadata inspection (`stury_inspect`), and paginated JSON views (`stury_doc_page_json`).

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

STURY_PAGE_INCLUDE_FACTS :: u32(1) << 0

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

// ---- Shared compact JSON serialization helpers (zero temp_allocator)

@(private)
jb_str :: proc(b: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	if len(s) == 0 { return nil }
	_, err := append(b, ..transmute([]u8)s)
	return err
}

@(private)
jb_byte :: proc(b: ^[dynamic]u8, ch: u8) -> runtime.Allocator_Error {
	_, err := append(b, ch)
	return err
}

@(private)
jb_i64 :: proc(b: ^[dynamic]u8, v: i64) -> runtime.Allocator_Error {
	tmp: [24]u8
	k := spell.put_i64(raw_data(tmp[:]), v)
	return jb_str(b, string(tmp[:k]))
}

@(private)
jb_u64 :: proc(b: ^[dynamic]u8, v: u64) -> runtime.Allocator_Error {
	tmp: [24]u8
	k := spell.put_u64(raw_data(tmp[:]), v)
	return jb_str(b, string(tmp[:k]))
}

@(private)
jb_json_string :: proc(b: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	hex := "0123456789abcdef"
	jb_byte(b, '"') or_return
	start := 0
	for i := 0; i < len(s); {
		ch := s[i]
		if ch < 0x80 {
			if ch >= 0x20 && ch != '"' && ch != '\\' {
				i += 1
				continue
			}
			if i > start { jb_str(b, s[start:i]) or_return }
			switch ch {
			case '"':  jb_str(b, `\"`) or_return
			case '\\': jb_str(b, `\\`) or_return
			case '\b': jb_str(b, `\b`) or_return
			case '\f': jb_str(b, `\f`) or_return
			case '\n': jb_str(b, `\n`) or_return
			case '\r': jb_str(b, `\r`) or_return
			case '\t': jb_str(b, `\t`) or_return
			case:
				esc := [6]u8{'\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0x0F]}
				jb_str(b, string(esc[:])) or_return
			}
			i += 1
			start = i
		} else {
			r, w := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && w == 1 {
				if i > start { jb_str(b, s[start:i]) or_return }
				jb_str(b, `\uFFFD`) or_return
				i += 1
				start = i
			} else {
				i += w
			}
		}
	}
	if start < len(s) { jb_str(b, s[start:]) or_return }
	return jb_byte(b, '"')
}

@(private)
jb_key :: proc(b: ^[dynamic]u8, first: ^bool, key: string) -> runtime.Allocator_Error {
	if !first^ { jb_byte(b, ',') or_return }
	first^ = false
	jb_json_string(b, key) or_return
	return jb_byte(b, ':')
}

@(private)
jb_steps :: proc(b: ^[dynamic]u8, steps: []tape.Step) -> runtime.Allocator_Error {
	jb_byte(b, '[') or_return
	for s, i in steps {
		if i > 0 { jb_byte(b, ',') or_return }
		#partial switch v in s {
		case tape.Name:  jb_json_string(b, string(v)) or_return
		case tape.Index: jb_i64(b, i64(v)) or_return
		case tape.All:   jb_json_string(b, "*") or_return
		case:            jb_str(b, "null") or_return
		}
	}
	return jb_byte(b, ']')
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

@(private = "file", rodata)
FACT_NAMES := [tape.Fact_Kind]string {
	.Comment          = "comment",
	.Comment_Inline   = "comment_inline",
	.Comment_Foot     = "comment_foot",
	.Tag              = "tag",
	.Tag_Number       = "tag_number",
	.Anchor           = "anchor",
	.Alias            = "alias",
	.Instruction      = "instruction",
	.Instruction_Foot = "instruction_foot",
	.Doctype          = "doctype",
	.Directive        = "directive",
	.Attribute        = "attribute",
	.Namespace        = "namespace",
	.Style            = "style",
	.Name             = "name",
	.Content          = "content",
	.Absent           = "absent",
	.Template_Syntax  = "template_syntax",
	.Formula          = "formula",
	.Merge            = "merge",
	.Hidden           = "hidden",
	.Link             = "link",
	.Table            = "table",
	.Defined_Name     = "defined_name",
	.Auto_Filter      = "auto_filter",
}

@(private = "file")
kind_name :: proc "contextless" (k: tape.Kind) -> string {
	#partial switch k {
	case .Null:          return "null"
	case .False, .True:  return "boolean"
	case .Number:        return "number"
	case .String:        return "string"
	case .Plain:         return "plain"
	case .Bytes:         return "bytes"
	case .Array:         return "array"
	case .Object:        return "object"
	}
	return "unknown"
}

@(private = "file")
inspect_generic_doc_json :: proc(
	b: ^[dynamic]u8,
	doc: ^tape.Document,
	fmt_name: string,
	size_bytes: int,
	alloc: runtime.Allocator,
) -> runtime.Allocator_Error {
	jb_byte(b, '{') or_return
	first := true
	jb_key(b, &first, "format") or_return
	jb_json_string(b, fmt_name) or_return
	jb_key(b, &first, "size_bytes") or_return
	jb_u64(b, u64(size_bytes)) or_return
	jb_key(b, &first, "node_count") or_return
	jb_u64(b, u64(len(doc.nodes))) or_return

	root_kind := doc.nodes[tape.ROOT].kind if len(doc.nodes) > 0 else tape.Kind.Null
	jb_key(b, &first, "root_kind") or_return
	jb_json_string(b, kind_name(root_kind)) or_return

	decode_scratch := make([dynamic]u8, 0, 128, alloc)
	defer delete(decode_scratch)

	r := tape.Reader{doc = doc}
	if len(doc.nodes) > 0 && root_kind == .Array {
		cnt, _, lerr := tape.length(r, tape.ROOT, alloc)
		if lerr != nil { return lerr }
		jb_key(b, &first, "num_rows") or_return
		jb_u64(b, u64(cnt)) or_return

		if elem0, ep := tape.element(r, tape.ROOT, 0); ep == .Found && doc.nodes[elem0].kind == .Object {
			it, _, cerr := tape.children(r, elem0, alloc)
			if cerr != nil { return cerr }
			defer tape.destroy_children(&it)
			jb_key(b, &first, "columns") or_return
			jb_byte(b, '[') or_return
			for ci := 0; ci < 128; ci += 1 {
				k, _, np := tape.next_child(r, &it, .All)
				if np != .Found { break }
				if ci > 0 { jb_byte(b, ',') or_return }
				ktok := doc.nodes[k] if k != tape.NO_NODE else tape.cell_key(r, it)
				ks, st := tape.decode_text_into(doc, ktok, &decode_scratch)
				if st == .Out_Of_Memory { return .Out_Of_Memory }
				jb_json_string(b, ks if st == .Ok else "") or_return
			}
			jb_byte(b, ']') or_return
		}
	} else if len(doc.nodes) > 0 && root_kind == .Object {
		it, _, cerr := tape.children(r, tape.ROOT, alloc)
		if cerr != nil { return cerr }
		defer tape.destroy_children(&it)
		jb_key(b, &first, "keys") or_return
		jb_byte(b, '[') or_return
		for ki := 0; ki < 128; ki += 1 {
			k, _, np := tape.next_child(r, &it, .All)
			if np != .Found { break }
			if ki > 0 { jb_byte(b, ',') or_return }
			ks, st := tape.decode_text_into(doc, k, &decode_scratch)
			if st == .Out_Of_Memory { return .Out_Of_Memory }
			jb_json_string(b, ks if st == .Ok else "") or_return
		}
		jb_byte(b, ']') or_return
	}

	jb_key(b, &first, "facts") or_return
	jb_byte(b, '[') or_return
	fi := 0
	for fk in tape.Fact_Kind {
		if fk in doc.present {
			if fi > 0 { jb_byte(b, ',') or_return }
			jb_json_string(b, FACT_NAMES[fk]) or_return
			fi += 1
		}
	}
	jb_byte(b, ']') or_return
	jb_key(b, &first, "facts_mask") or_return
	jb_u64(b, u64(facts_to_u32(doc.present))) or_return
	return jb_byte(b, '}')
}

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
	json_bytes, ierr := engine.inspect_to_json(eff_src, spec, ro, "", heap_alloc)
	if ierr == nil {
		defer delete(json_bytes, heap_alloc)
		return finish_arena_out(a, json_bytes, {}, out_json, out_json_len, nil)
	}

	switch iv in ierr {
	case tape.Error:
		return err_from_tape(a, iv, eff_src, engine.format_handle_of_id(id))
	case engine.Inspect_Unsupported:
		doc, berr := engine.build(eff_src, spec, ro, heap_alloc)
		if berr != nil {
			return err_from_tape(a, berr, eff_src, engine.format_handle_of_id(id))
		}
		defer tape.destroy_document(&doc)

		buf := make([dynamic]u8, 0, 256, heap_alloc)
		defer delete(buf)
		if jerr := inspect_generic_doc_json(&buf, &doc, iv.format_name, len(eff_src), heap_alloc); jerr != nil {
			return err_static(.No_Memory, "out of memory")
		}
		return finish_arena_out(a, buf[:], {}, out_json, out_json_len, nil)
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

// ---- stury_doc_page_json

@(private = "file")
append_unique_header :: proc(headers: ^[dynamic]string, seen: ^map[string]string, name: string, alloc: runtime.Allocator) -> (hdr: string, aerr: runtime.Allocator_Error) {
	if existing, ok := seen[name]; ok {
		return existing, nil
	}
	cloned, cerr := strings.clone(name, alloc)
	if cerr != nil {
		return "", cerr
	}
	if _, merr := map_insert(seen, cloned, cloned); merr != nil {
		delete(cloned, alloc)
		return "", merr
	}
	if _, perr := append(headers, cloned); perr != nil {
		delete_key(seen, cloned)
		delete(cloned, alloc)
		return "", perr
	}
	return cloned, nil
}

@(private = "file")
append_cell_facts_entry :: proc(
	facts_buf: ^[dynamic]u8,
	first_fact: ^bool,
	doc: ^tape.Document,
	cell_node: tape.Node_Index,
	row_idx: u64,
	col_key: string,
	col_is_idx: bool,
	col_idx: int,
	ptr_scratch: ^[dynamic]u8,
) -> runtime.Allocator_Error {
	facts := tape.facts_of(doc, cell_node)
	if len(facts) == 0 {
		return nil
	}
	formula_str, comment_str, merge_str, link_str: string
	for f in facts {
		#partial switch f.kind {
		case .Formula:
			formula_str = string(tape.fact_body(doc, f))
		case .Comment, .Comment_Inline, .Comment_Foot:
			comment_str = string(tape.fact_body(doc, f))
		case .Merge:
			merge_str = string(tape.fact_body(doc, f))
		case .Link:
			link_str = string(tape.fact_body(doc, f))
		}
	}
	if len(formula_str) == 0 && len(comment_str) == 0 && len(merge_str) == 0 && len(link_str) == 0 {
		return nil
	}

	clear(ptr_scratch)
	jb_byte(ptr_scratch, '/') or_return
	jb_u64(ptr_scratch, row_idx) or_return
	jb_byte(ptr_scratch, '/') or_return
	if col_is_idx {
		jb_i64(ptr_scratch, i64(col_idx)) or_return
	} else {
		jb_rfc6901_segment(ptr_scratch, col_key) or_return
	}

	jb_key(facts_buf, first_fact, string(ptr_scratch[:])) or_return
	jb_byte(facts_buf, '{') or_return
	ff := true
	if len(formula_str) > 0 {
		jb_key(facts_buf, &ff, "formula") or_return
		jb_json_string(facts_buf, formula_str) or_return
	}
	if len(comment_str) > 0 {
		jb_key(facts_buf, &ff, "comment") or_return
		jb_json_string(facts_buf, comment_str) or_return
	}
	if len(merge_str) > 0 {
		jb_key(facts_buf, &ff, "merge") or_return
		jb_json_string(facts_buf, merge_str) or_return
	}
	if len(link_str) > 0 {
		jb_key(facts_buf, &ff, "link") or_return
		jb_json_string(facts_buf, link_str) or_return
	}
	return jb_byte(facts_buf, '}')
}

@(private = "file")
build_doc_page_json :: proc(
	buf: ^[dynamic]u8,
	doc: ^tape.Document,
	offset: u64,
	eff_limit: u64,
	flags: u32,
	alloc: runtime.Allocator,
) -> (total_rows: u64, aerr: runtime.Allocator_Error) {
	include_facts := (flags & STURY_PAGE_INCLUDE_FACTS) != 0 &&
		(doc.present & {.Formula, .Comment, .Comment_Inline, .Comment_Foot, .Merge, .Link} != {})

	headers := make([dynamic]string, 0, 16, alloc)
	seen := make(map[string]string, 16, alloc)
	defer {
		for h in headers { delete(h, alloc) }
		delete(headers)
		delete(seen)
	}

	rows_buf := make([dynamic]u8, 0, 1024, alloc)
	defer delete(rows_buf)

	facts_buf := make([dynamic]u8, 0, 64, alloc)
	defer delete(facts_buf)
	ptr_scratch := make([dynamic]u8, 0, 64, alloc)
	defer delete(ptr_scratch)
	decode_scratch := make([dynamic]u8, 0, 128, alloc)
	defer delete(decode_scratch)
	seen_row_facts := make(map[string]struct{}, 16, alloc)
	defer delete(seen_row_facts)
	first_fact := true

	r := tape.Reader{doc = doc}
	if len(doc.nodes) > 0 && doc.nodes[tape.ROOT].kind == .Array {
		cnt, _, lerr := tape.length(r, tape.ROOT, alloc)
		if lerr != nil { return 0, lerr }
		total_rows = u64(max(cnt, 0))

		if offset < total_rows && eff_limit > 0 {
			it, _, cerr := tape.children(r, tape.ROOT, alloc)
			if cerr != nil { return 0, cerr }
			defer tape.destroy_children(&it)

			h: query.Heap
			query.heap_init(&h, alloc)
			defer query.heap_destroy(&h)
			doc_val, dst := query.document_value(&h, doc^, owned = false)
			if dst != .Ok { return 0, .Out_Of_Memory }
			defer query.release(&h, doc_val)
			if doc_val.kind != .Node { return 0, .Out_Of_Memory }

			idx: u64 = 0
			emitted: u64 = 0
			max_array_cols := 0
			saw_object := false
			for emitted < eff_limit {
				_, child, np := tape.next_child(r, &it, .All)
				if np != .Found { break }
				if idx >= offset {
					if emitted > 0 { jb_byte(&rows_buf, ',') or_return }
					child_kind := doc.nodes[child].kind
					if child_kind == .Object {
						saw_object = true
						cit, _, ccerr := tape.children(r, child, alloc)
						if ccerr != nil { return 0, ccerr }
						defer tape.destroy_children(&cit)
						if include_facts { clear(&seen_row_facts) }
						for {
							kidx, val_node, cnp := tape.next_child(r, &cit, .All)
							if cnp != .Found { break }
							ktok := doc.nodes[kidx] if kidx != tape.NO_NODE else tape.cell_key(r, cit)
							ks, st := tape.decode_text_into(doc, ktok, &decode_scratch)
							if st == .Out_Of_Memory { return 0, .Out_Of_Memory }
							if st == .Ok {
								hdr := append_unique_header(&headers, &seen, ks, alloc) or_return
								if include_facts && hdr not_in seen_row_facts {
									if _, merr := map_insert(&seen_row_facts, hdr, struct{}{}); merr != nil {
										return 0, merr
									}
									append_cell_facts_entry(&facts_buf, &first_fact, doc, val_node, idx, hdr, false, 0, &ptr_scratch) or_return
								}
							}
						}
					} else if child_kind == .Array {
						cit, _, ccerr := tape.children(r, child, alloc)
						if ccerr != nil { return 0, ccerr }
						defer tape.destroy_children(&cit)
						ci := 0
						for {
							_, val_node, cnp := tape.next_child(r, &cit, .All)
							if cnp != .Found { break }
							if include_facts {
								append_cell_facts_entry(&facts_buf, &first_fact, doc, val_node, idx, "", true, ci, &ptr_scratch) or_return
							}
							ci += 1
						}
						if ci > max_array_cols { max_array_cols = ci }
					}
					if query.write_document_node_json(&h, &rows_buf, doc_val, child) != .Ok {
						return 0, .Out_Of_Memory
					}
					emitted += 1
				}
				idx += 1
			}
			if !saw_object && max_array_cols > 0 {
				for ci in 0 ..< max_array_cols {
					tmp: [32]u8
					copy(tmp[:4], "col_")
					k := spell.put_i64(raw_data(tmp[4:]), i64(ci + 1))
					_ = append_unique_header(&headers, &seen, string(tmp[:4 + k]), alloc) or_return
				}
			}
		}
	} else if len(doc.nodes) > 0 {
		total_rows = 1
		if offset == 0 && eff_limit > 0 {
			if doc.nodes[tape.ROOT].kind == .Object {
				cit, _, ccerr := tape.children(r, tape.ROOT, alloc)
				if ccerr != nil { return 0, ccerr }
				defer tape.destroy_children(&cit)
				if include_facts { clear(&seen_row_facts) }
				for {
					kidx, val_node, cnp := tape.next_child(r, &cit, .All)
					if cnp != .Found { break }
					ktok := doc.nodes[kidx] if kidx != tape.NO_NODE else tape.cell_key(r, cit)
					ks, st := tape.decode_text_into(doc, ktok, &decode_scratch)
					if st == .Out_Of_Memory { return 0, .Out_Of_Memory }
					if st == .Ok {
						hdr := append_unique_header(&headers, &seen, ks, alloc) or_return
						if include_facts && hdr not_in seen_row_facts {
							if _, merr := map_insert(&seen_row_facts, hdr, struct{}{}); merr != nil {
								return 0, merr
							}
							append_cell_facts_entry(&facts_buf, &first_fact, doc, val_node, 0, hdr, false, 0, &ptr_scratch) or_return
						}
					}
				}
			} else if include_facts {
				append_cell_facts_entry(&facts_buf, &first_fact, doc, tape.ROOT, 0, "", true, 0, &ptr_scratch) or_return
			}
			h: query.Heap
			query.heap_init(&h, alloc)
			defer query.heap_destroy(&h)
			doc_val, dst := query.document_value(&h, doc^, owned = false)
			if dst != .Ok { return 0, .Out_Of_Memory }
			defer query.release(&h, doc_val)
			if query.write_document_node_json(&h, &rows_buf, doc_val, tape.ROOT) != .Ok {
				return 0, .Out_Of_Memory
			}
		}
	}

	jb_byte(buf, '{') or_return
	first := true
	jb_key(buf, &first, "total_rows") or_return
	jb_u64(buf, total_rows) or_return
	jb_key(buf, &first, "offset") or_return
	jb_u64(buf, offset) or_return
	jb_key(buf, &first, "limit") or_return
	jb_u64(buf, eff_limit) or_return
	jb_key(buf, &first, "headers") or_return
	jb_byte(buf, '[') or_return
	for hdr, hi in headers {
		if hi > 0 { jb_byte(buf, ',') or_return }
		jb_json_string(buf, hdr) or_return
	}
	jb_str(buf, `],"rows":[`) or_return
	jb_str(buf, string(rows_buf[:])) or_return
	jb_byte(buf, ']') or_return
	if (flags & STURY_PAGE_INCLUDE_FACTS) != 0 {
		jb_str(buf, `,"cell_facts":{`) or_return
		jb_str(buf, string(facts_buf[:])) or_return
		jb_byte(buf, '}') or_return
	}
	jb_byte(buf, '}') or_return
	return total_rows, nil
}

@(export)
stury_doc_page_json :: proc "c" (
	a: ^Arena,
	doc: ^tape.Document,
	offset: u64,
	limit: u64,
	flags: u32,
	out_json: ^[^]u8,
	out_json_len: ^c.size_t,
	out_total_rows: ^u64,
) -> Err {
	context = runtime.default_context()
	if out_total_rows != nil {
		out_total_rows^ = 0
	}
	if perr := prepare_arena_out(a, out_json, out_json_len, nil); perr.code != .Ok {
		return perr
	}
	if doc == nil {
		return err_static(.Invalid_Arg, "null document")
	}
	if flags & ~STURY_PAGE_INCLUDE_FACTS != 0 {
		return err_static(.Invalid_Arg, "unknown flags")
	}

	heap_alloc := runtime.default_allocator()
	eff_limit := limit if limit > 0 else u64(100)
	buf := make([dynamic]u8, 0, 1024, heap_alloc)
	defer delete(buf)

	total_rows, aerr := build_doc_page_json(&buf, doc, offset, eff_limit, flags, heap_alloc)
	if aerr != nil {
		return err_static(.No_Memory, "out of memory")
	}
	if out_total_rows != nil {
		out_total_rows^ = total_rows
	}
	return finish_arena_out(a, buf[:], {}, out_json, out_json_len, nil)
}
