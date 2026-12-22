package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:slice"
import "stury:lib/base/spell"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"

// Unified iterative walker emitting tokens from `root` to `sink`.
@(private)
value_emit_tokens :: proc(
	h: ^query.Heap,
	root: query.Value,
	sink: rawptr,
	take: proc(sink: rawptr, kind: engine.Write_Token_Kind, text: string) -> engine.Write_Error,
	rs: ^Render_Scratch = nil,
	raw_bytes: proc(sink: rawptr, data: []u8) -> engine.Write_Error = nil,
	allow_nonfinite := false,
	take_date: proc(sink: rawptr, text: string, dk: tape.Date_Kind) -> engine.Write_Error = nil,
) -> bool {
	local_stack: [dynamic]Token_Task
	local_ch: [dynamic]Token_Task
	local_num: [dynamic]u8
	stack: ^[dynamic]Token_Task
	ch: ^[dynamic]Token_Task
	num_buf: ^[dynamic]u8
	if rs != nil {
		if rs.tasks.allocator.procedure == nil { rs.tasks.allocator = h.allocator }
		if rs.children.allocator.procedure == nil { rs.children.allocator = h.allocator }
		if rs.num_buf.allocator.procedure == nil { rs.num_buf.allocator = h.allocator }
		clear(&rs.tasks)
		clear(&rs.children)
		clear(&rs.num_buf)
		stack, ch, num_buf = &rs.tasks, &rs.children, &rs.num_buf
	} else {
		local_stack = make([dynamic]Token_Task, 0, 16, h.allocator)
		local_ch = make([dynamic]Token_Task, 0, 8, h.allocator)
		local_num = make([dynamic]u8, 0, 32, h.allocator)
		stack, ch, num_buf = &local_stack, &local_ch, &local_num
	}
	defer {
		for item in stack^ { query.release(h, item.k); query.release(h, item.v) }
		for item in ch^ { query.release(h, item.k); query.release(h, item.v) }
		if rs != nil {
			clear(&rs.tasks)
			clear(&rs.children)
		} else {
			delete(local_stack)
			delete(local_ch)
			delete(local_num)
		}
	}
	append(stack, Token_Task{v = query.retain(root)})
	for len(stack^) > 0 {
		t := pop(stack)
		if t.close {
			if take(sink, .Close, "") != nil { return false }
			continue
		}
		if t.k.kind != .Absent {
			ok := take(sink, .Key, query.text_of(t.k)) == nil
			query.release(h, t.k)
			if !ok { query.release(h, t.v); return false }
		}
		v := t.v
		defer query.release(h, v)
		#partial switch query.type_of(v) {
		case .Absent, .Null: if take(sink, .Null, "") != nil { return false }
		case .False:         if take(sink, .False, "") != nil { return false }
		case .True:          if take(sink, .True, "") != nil { return false }
		case .String:
			dk := query.value_date_kind(h, v) if take_date != nil else .None
			if dk != .None {
				if take_date(sink, query.text_of(v), dk) != nil { return false }
			} else if take(sink, .String, query.text_of(v)) != nil {
				return false
			}
		case .Bytes:
			if raw_bytes != nil {
				if raw_bytes(sink, query.bytes_of(v)) != nil { return false }
			} else {
				b64, bst := query.encode_base(h, string(query.bytes_of(v)), .Base64, true)
				if bst != .Ok { return false }
				defer query.release(h, b64)
				if take(sink, .String, query.text_of(b64)) != nil { return false }
			}
		case .Number:
			nf_text := ""
			if allow_nonfinite {
				if v.kind == .Double {
					nf_text = spell.nonfinite_f64(v.f)
				} else if v.kind == .Node || v.kind == .Overlay {
					nv, nst := query.number_of(h, v)
					if nst != .Ok { return false }
					if nv.kind == .Double { nf_text = spell.nonfinite_f64(nv.f) }
					query.release(h, nv)
				}
			}
			if nf_text != "" {
				if take(sink, .Number, nf_text) != nil { return false }
			} else {
				clear(num_buf)
				if query.write_json(h, num_buf, v, {double = jq.jq_double}) != .Ok || take(sink, .Number, string(num_buf[:])) != nil {
					return false
				}
			}
		case .Array, .Object:
			is_obj := query.type_of(v) == .Object
			if take(sink, .Object if is_obj else .Array, "") != nil { return false }
			c, cs := query.cursor_open(h, v)
			if cs != .Ok { return false }
			defer query.cursor_close(&c)
			clear(ch)
			for {
				ck, cx, more, ns := query.cursor_next(h, &c)
				if ns != .Ok { return false }
				if !more { break }
				append(ch, Token_Task{k = ck if is_obj else query.ABSENT, v = cx})
				if !is_obj { query.release(h, ck) }
			}
			append(stack, Token_Task{close = true})
			#reverse for item in ch^ { append(stack, item) }
			clear(ch)
		}
	}
	return true
}

@(private = "file")
Tab_Sink :: struct {
	tw:  ^engine.Dsv_Writer,
	err: engine.Write_Error,
}

@(private = "file")
table_writer_sink :: proc(sink: rawptr, kind: engine.Write_Token_Kind, text: string) -> engine.Write_Error {
	s := (^Tab_Sink)(sink)
	err := engine.dsv_writer_token(s.tw, kind, text)
	if err != nil { s.err = err }
	return err
}

@(private)
write_table_row :: proc(h: ^query.Heap, v: query.Value, tw: ^engine.Dsv_Writer, rs: ^Render_Scratch = nil) -> (bool, engine.Write_Error) {
	s := Tab_Sink{tw = tw}
	ok := value_emit_tokens(h, v, &s, table_writer_sink, rs)
	return ok, s.err
}

// Unified streaming collector for `--to table` and `--to markdown`.
@(private)
Render_Table_Writer :: struct {
	kind:      Output_Render,
	ropts:     engine.Render_Options,
	tokens:    engine.Write_Token_Tape,
	count:     u64,
	failed:    bool,
	err:       engine.Write_Error,
	sink:      io.Writer,
	allocator: runtime.Allocator,
}

@(private)
render_table_writer_start :: proc(rtw: ^Render_Table_Writer, kind: Output_Render, o: ^Options, sink_w: io.Writer, alloc: runtime.Allocator) -> bool {
	rtw^ = {kind = kind, ropts = cli_render_opts(o), sink = sink_w, allocator = alloc}
	if kind != .Table && kind != .Markdown {
		rtw.err = tape.Bad_Option{"to"}
		return false
	}
	if err := engine.token_tape_start(&rtw.tokens, true, 0, alloc); err != nil {
		rtw.err, rtw.kind = err, .None
		return false
	}
	return true
}

@(private = "file")
token_tape_emit_value :: proc(
	tokens: ^engine.Write_Token_Tape,
	err_out: ^engine.Write_Error,
	failed: ^bool,
	count: ^u64,
	h: ^query.Heap,
	v: query.Value,
	rs: ^Render_Scratch = nil,
	allow_raw_bytes := false,
	allow_nonfinite := false,
	has_dates: ^bool = nil,
) -> bool {
	if failed^ { return false }
	Ctx :: struct {
		tokens:    ^engine.Write_Token_Tape,
		err_out:   ^engine.Write_Error,
		has_dates: ^bool,
	}
	ctx := Ctx{tokens = tokens, err_out = err_out, has_dates = has_dates}
	sink :: proc(s: rawptr, kind: engine.Write_Token_Kind, text: string) -> engine.Write_Error {
		c := (^Ctx)(s)
		err := engine.token_tape_take(c.tokens, kind, text)
		if err != nil { c.err_out^ = err }
		return err
	}
	bytes_sink :: proc(s: rawptr, data: []u8) -> engine.Write_Error {
		c := (^Ctx)(s)
		err := engine.token_tape_bytes(c.tokens, data)
		if err != nil { c.err_out^ = err }
		return err
	}
	date_sink :: proc(s: rawptr, text: string, dk: tape.Date_Kind) -> engine.Write_Error {
		c := (^Ctx)(s)
		err := engine.token_tape_take(c.tokens, .String, text)
		if err != nil {
			c.err_out^ = err
			return err
		}
		c.tokens.nodes[len(c.tokens.nodes) - 1].spelling |= tape.date_bits(dk)
		c.tokens.present += {.Tag}
		c.has_dates^ = true
		return nil
	}
	if !value_emit_tokens(
		h,
		v,
		&ctx,
		sink,
		rs,
		raw_bytes = bytes_sink if allow_raw_bytes else nil,
		allow_nonfinite = allow_nonfinite,
		take_date = date_sink if has_dates != nil else nil,
	) {
		failed^ = true
		return false
	}
	count^ += 1
	return true
}

@(private)
render_table_writer_value :: proc(rtw: ^Render_Table_Writer, h: ^query.Heap, v: query.Value, rs: ^Render_Scratch = nil) -> bool {
	return token_tape_emit_value(&rtw.tokens, &rtw.err, &rtw.failed, &rtw.count, h, v, rs)
}

@(private)
render_table_writer_drop :: proc(rtw: ^Render_Table_Writer) {
	if rtw == nil { return }
	engine.token_tape_drop(&rtw.tokens)
	rtw^ = {}
}

@(private)
render_table_writer_end :: proc(rtw: ^Render_Table_Writer) -> (err: engine.Write_Error, msg: string) {
	if rtw == nil { return nil, "" }
	defer render_table_writer_drop(rtw)
	if rtw.failed || rtw.count == 0 { return nil, "" }
	if !engine.token_tape_done(&rtw.tokens) {
		return engine.Write_Refused{tape.Node_Index(rtw.tokens.seq.taken), .Malformed}, ""
	}
	doc, derr := engine.token_tape_document(&rtw.tokens)
	if derr != nil { return derr, "" }
	root := tape.Node_Index(1) if rtw.count == 1 else tape.ROOT
	ro := rtw.ropts
	ro.node = root
	werr := write_doc_render_to(rtw.sink, &doc, rtw.kind, ro, rtw.allocator)
	if werr != nil {
		if _, is_io := werr.(io.Error); !is_io {
			return werr, write_error_string_ctx(werr, &doc, nil, rtw.allocator, root)
		}
	}
	return werr, ""
}

// Unified buffered collector for `--to parquet`, `--to arrow`, `--to arrow:stream`, and sheet formats.
// Buffers emitted values into a single array tape (unwrapping a single top-level array without double-wrapping)
// and emits the output file once on finish so errors never leak partial binary bytes to stdout.
@(private)
Columnar_Writer :: struct {
	to_spec:         engine.Spec,
	write_opts:      engine.Write_Options,
	tokens:          engine.Write_Token_Tape,
	bstury_docs:     [dynamic]tape.Document,
	is_bstury:       bool,
	max_depth:       int,
	count:           u64,
	allow_raw_bytes: bool,
	allow_dates:     bool,
	is_binary:       bool,
	has_dates:       bool,
	failed:          bool,
	err:             engine.Write_Error,
	sink:            io.Writer,
	out_schema:      ^schema.Compiled,
	skip_formats:    rules.String_Formats,
	budget:          tape.Budget,
	compress:        Compress_Mode,
	compress_level:  int,
	allocator:       runtime.Allocator,
}

@(private)
columnar_writer_start :: proc(cw: ^Columnar_Writer, to_spec: engine.Spec, wopts: engine.Write_Options, max_depth: int, sink_w: io.Writer, alloc: runtime.Allocator) -> bool {
	cw^ = {to_spec = to_spec, write_opts = wopts, max_depth = max_depth, sink = sink_w, allocator = alloc}
	if te, tok := engine.entry_of_spec(to_spec); tok {
		cw.is_binary = te.binary
		if te.family == .Bstury {
			cw.is_bstury = true
			cw.bstury_docs.allocator = alloc
			return true
		}
		if te.family == .Parquet || te.family == .Arrow {
			cw.allow_raw_bytes = true
			cw.allow_dates = true
		} else if te.family == .Sheet {
			// Dates must survive the tape as dated spellings so the sheet writer spells serials /
			// ODF date values instead of plain strings (as Parquet/Arrow already restore `.Dates`).
			cw.allow_dates = true
		}
	}
	if err := engine.token_tape_start(&cw.tokens, true, max_depth, alloc); err != nil {
		cw.err = err
		return false
	}
	if cw.allow_raw_bytes {
		cw.tokens.allow_nonfinite = true
	}
	return true
}

@(private)
columnar_writer_value :: proc(cw: ^Columnar_Writer, h: ^query.Heap, v: query.Value, rs: ^Render_Scratch = nil) -> bool {
	if cw.is_bstury {
		if cw.failed { return false }
		doc, derr := engine.value_to_document(h, v, preserve_bytes = true, max_depth = cw.max_depth, double_fmt = jq.jq_double, allocator = cw.allocator)
		if derr != nil {
			cw.err = derr
			cw.failed = true
			return false
		}
		if _, aerr := append(&cw.bstury_docs, doc); aerr != nil {
			tape.destroy_document(&doc)
			cw.err = aerr
			cw.failed = true
			return false
		}
		cw.count += 1
		return true
	}
	return token_tape_emit_value(
		&cw.tokens,
		&cw.err,
		&cw.failed,
		&cw.count,
		h,
		v,
		rs,
		allow_raw_bytes = cw.allow_raw_bytes,
		allow_nonfinite = cw.tokens.allow_nonfinite,
		has_dates = &cw.has_dates if cw.allow_dates else nil,
	)
}

@(private)
columnar_writer_drop :: proc(cw: ^Columnar_Writer) {
	if cw == nil { return }
	for &d in cw.bstury_docs {
		tape.destroy_document(&d)
	}
	delete(cw.bstury_docs)
	engine.token_tape_drop(&cw.tokens)
	cw^ = {}
}

@(private = "file")
cw_check_doc_node :: proc(cw: ^Columnar_Writer, doc: ^tape.Document, at: tape.Node_Index, chk_seed: u64, sink: ^engine.Check_Sink) -> bool {
	res := engine.check_document_node(doc, at, &cw.out_schema.plan, {best_match = true, skip_formats = cw.skip_formats, budget = cw.budget, seed = chk_seed}, sink, cw.allocator)
	ok := res.valid
	engine.check_result_destroy(&res)
	return ok
}

@(private = "file")
cw_report_schema_errors :: proc(sink: ^engine.Check_Sink, stderr_w: io.Writer, alloc: runtime.Allocator) {
	if stderr_w.procedure == nil { return }
	for ce in sink.entries {
		loc := ce.instance_location if ce.instance_location != "" else "/"
		emsg, _ := schema.error_message(ce, alloc)
		fmt.wprintf(stderr_w, "stury: schema error: %s at %s\n", emsg, loc)
		delete(emsg, alloc)
	}
}

@(private)
columnar_writer_end :: proc(cw: ^Columnar_Writer, stderr_w: io.Writer = {}, empty_cols: []string = nil, sort_keys := false) -> (err: engine.Write_Error, msg: string, schema_failed: bool) {
	if cw == nil { return nil, "", false }
	defer columnar_writer_drop(cw)
	if cw.failed { return nil, "", false }
	if cw.is_bstury {
		if cw.out_schema != nil && cw.out_schema.description != nil {
			check_sink: engine.Check_Sink
			engine.check_sink_init(&check_sink, cw.allocator)
			defer engine.check_sink_destroy(&check_sink)
			chk_seed := tape.random_seed()
			valid_all := true
			for &d in cw.bstury_docs {
				if !cw_check_doc_node(cw, &d, tape.ROOT, chk_seed, &check_sink) { valid_all = false }
			}
			if !valid_all {
				cw_report_schema_errors(&check_sink, stderr_w, cw.allocator)
				return nil, "", true
			}
		}
		werr := engine.bstury_write_documents_to(cw.sink, cw.bstury_docs[:], {
			compression       = .Zstd if cw.compress == .Zstd else .None,
			compression_level = cw.compress_level,
			origin_framing    = .Single if len(cw.bstury_docs) == 1 else .Lines,
			preserve_styles   = true,
			preserve_archive  = true,
			exact_numbers     = true,
		}, cw.allocator)
		if werr != nil {
			if _, is_io := werr.(io.Error); !is_io {
				d0 := &cw.bstury_docs[0] if len(cw.bstury_docs) > 0 else nil
				return werr, write_error_string_ctx(werr, d0, cw.to_spec, cw.allocator, tape.ROOT), false
			}
			return werr, "", false
		}
		return nil, "", false
	}
	if !engine.token_tape_done(&cw.tokens) {
		return engine.Write_Refused{tape.Node_Index(cw.tokens.seq.taken), .Malformed}, "", false
	}
	doc, derr := engine.token_tape_document(&cw.tokens)
	if derr != nil { return derr, "", false }
	if cw.has_dates {
		doc.flags += {.Dates}
	}
	wopts := cw.write_opts
	wopts.node = tape.Node_Index(1) if cw.count == 1 else tape.ROOT
	schema_desc: ^engine.Schema_Description
	if cw.out_schema != nil && cw.out_schema.description != nil {
		desc := cw.out_schema.description
		schema_desc = desc
		// Validate the assembled table output against `--schema` before writing columnar bytes.
		table_root := tape.Node_Index(1) if (cw.count == 1 && len(doc.nodes) > 1 && doc.nodes[1].kind == .Array) else tape.ROOT
		root_is_arr := engine.schema_root_is_array(desc)
		check_sink: engine.Check_Sink
		engine.check_sink_init(&check_sink, cw.allocator)
		defer engine.check_sink_destroy(&check_sink)
		chk_seed := tape.random_seed()
		valid_all := true
		if root_is_arr {
			valid_all = cw_check_doc_node(cw, &doc, table_root, chk_seed, &check_sink)
		} else if int(table_root) < len(doc.nodes) && doc.nodes[table_root].kind == .Array {
			end := tape.node_after(&doc, table_root)
			for cur := table_root + 1; cur < end; cur = tape.node_after(&doc, cur) {
				if !cw_check_doc_node(cw, &doc, cur, chk_seed, &check_sink) { valid_all = false }
			}
		} else {
			valid_all = cw_check_doc_node(cw, &doc, wopts.node, chk_seed, &check_sink)
		}
		if !valid_all {
			cw_report_schema_errors(&check_sink, stderr_w, cw.allocator)
			return nil, "", true
		}
	}
	empty_desc: rules.Description
	has_empty_desc := false
	defer if has_empty_desc {
		for &obj in empty_desc.objects { delete(obj.members, cw.allocator) }
		delete(empty_desc.nodes)
		delete(empty_desc.arrays)
		delete(empty_desc.objects)
	}
	if schema_desc == nil && cw.count == 0 && len(empty_cols) > 0 {
		if te, tok := engine.entry_of_spec(cw.to_spec); tok && (te.family == .Parquet || te.family == .Arrow) {
			cols := empty_cols
			sorted_cols: []string
			if sort_keys && len(cols) > 1 {
				if sc, serr := make([]string, len(cols), cw.allocator); serr == nil {
					copy(sc, cols)
					slice.sort(sc)
					sorted_cols = sc
					cols = sorted_cols
				} else {
					return serr, "", false
				}
			}
			defer delete(sorted_cols, cw.allocator)
			empty_desc = rules.description_init(cw.allocator)
			has_empty_desc = true
			row_members, merr := make([]rules.Member, len(cols), cw.allocator)
			if merr != nil { return merr, "", false }
			if _, aerr := append(&empty_desc.objects, rules.Object{members = row_members, additional = rules.NONE, keys = rules.NONE}); aerr != nil {
				delete(row_members, cw.allocator)
				return aerr, "", false
			}
			for cname, ci in cols {
				row_members[ci] = {name = cname, node = 2, required = false}
			}
			if _, aerr := append(&empty_desc.arrays, rules.Array{items = 1}); aerr != nil { return aerr, "", false }
			root_node := rules.Node{kinds = {.Array}, array = 0, object = -1, attributes = -1, resource = rules.NONE}
			row_node := rules.Node{kinds = {.Object}, array = -1, object = 0, attributes = -1, resource = rules.NONE}
			str_node := rules.Node{kinds = {.String, .Null}, array = -1, object = -1, attributes = -1, resource = rules.NONE}
			if _, aerr := append(&empty_desc.nodes, root_node, row_node, str_node); aerr != nil { return aerr, "", false }
			empty_desc.root = 0
			schema_desc = &empty_desc
		}
	}
	_, werr := engine.write_to(cw.sink, &doc, cw.to_spec, wopts, cw.allocator, schema_desc = schema_desc)
	if werr != nil {
		if _, is_io := werr.(io.Error); !is_io {
			return werr, write_error_string_ctx(werr, &doc, cw.to_spec, cw.allocator, wopts.node), false
		}
		return werr, "", false
	}
	if !cw.is_binary && wopts.indent == 0 && !wopts.tab {
		nl := [1]u8{'\n'}
		if !write_all_to(cw.sink, nl[:]) {
			return io.Error.Short_Write, "", false
		}
	}
	return nil, "", false
}

@(private)
target_facts_of :: proc "contextless" (o: ^Options, cfg: ^Render_Config) -> tape.Facts {
	if o == nil || cfg == nil || cfg.to_render != .None || !o.has_to {
		return {}
	}
	if te, ok := engine.entry_of_spec(cfg.to_spec); ok {
		if te.tabular {
			return {.Comment} if o.dsv_out.comment != 0 else {}
		}
		if te.format != nil {
			// Token-mediated query writes emit cell values only, stripping formulas and cell comments.
			if te.family == .Sheet {
				return te.format.facts - {.Formula, .Comment}
			}
			return te.format.facts
		}
	}
	return {}
}

@(private)
aux_set_source_facts :: proc "contextless" (sh: ^Shared_Query_State) -> (facts: tape.Facts) {
	if sh == nil || !sh.has_aux { return {} }
	for &b in sh.aux_set.bindings {
		if fe, ok := engine.entry_of_spec(b.spec); ok && fe.format != nil {
			facts += fe.format.facts
		}
	}
	return facts
}

@(private)
paths_source_facts :: proc(o: ^Options, paths: []string, alloc: runtime.Allocator) -> (facts: tape.Facts) {
	for p in paths {
		sp, _ := detect_file_spec(o, p, alloc)
		if fe, ok := engine.entry_of_spec(sp); ok && fe.format != nil {
			facts += fe.format.facts
		}
	}
	return facts
}

@(private)
watch_facts_for :: proc "contextless" (o: ^Options, cfg: ^Render_Config, sp: engine.Spec, extra_facts: tape.Facts = {}) -> tape.Facts {
	if o == nil || cfg == nil { return {} }
	tf := target_facts_of(o, cfg)
	src_facts := extra_facts
	if sp != nil {
		if fe, ok := engine.entry_of_spec(sp); ok && fe.format != nil {
			src_facts += fe.format.facts
		}
	}
	if o.with_attrs {
		src_facts -= {.Attribute}
	}
	// Spreadsheet targets drop workbook extras that no format spells as facts (they live in
	// the source document's flags): always watch that subset for sheet targets so the loud
	// value-only warning fires on query/render writes too. `doc_subtree_dropped_facts`
	// filters by the actual source flags, so non-spreadsheet sources never report it.
	sheet_subset: tape.Facts
	if o.has_to && cfg.to_spec != nil {
		if te, ok := engine.entry_of_spec(cfg.to_spec); ok && te.family == .Sheet {
			// Token-mediated query writes emit cell values only (stripping formulas, merges, styles, hidden, tables, defined names, auto-filters).
			sheet_subset = SHEET_WORKBOOK_EXTRA_FACTS
		}
	}
	if o.facts {
		return (src_facts - tf) + sheet_subset
	}
	if o.raw || o.join || o.raw0 || .Attribute in tf {
		return sheet_subset
	}
	watch: tape.Facts = sheet_subset
	if .Attribute in src_facts { watch += {.Attribute} }
	return watch
}

@(private)
record_dropped_facts :: #force_inline proc "contextless" (cfg: ^Render_Config, dropped: tape.Facts) {
	if cfg == nil || dropped == {} { return }
	_ = sync.atomic_or(&cfg.dropped_facts_bits, transmute(u32)dropped)
}

@(private)
take_dropped_facts :: #force_inline proc "contextless" (cfg: ^Render_Config) -> tape.Facts {
	if cfg == nil { return {} }
	return transmute(tape.Facts)sync.atomic_exchange(&cfg.dropped_facts_bits, 0)
}

@(private)
flush_dropped_facts :: proc(o: ^Options, cfg: ^Render_Config, stderr_w: io.Writer, disp: string) {
	if dr := take_dropped_facts(cfg); dr != {} {
		to_sp: engine.Spec = cfg.to_spec if cfg != nil && o.has_to else nil
		maybe_write_dropped_facts(o, nil, stderr_w, disp, dr, to_sp)
	}
}

@(private)
doc_subtree_dropped_facts :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, target_facts: tape.Facts) -> (dropped: tape.Facts) {
	if doc == nil { return {} }
	// Flag-derived workbook extras (formulas/merges/styles/hidden) are never stored as facts,
	// so token-mediated writes (which rebuild documents with empty flags) would lose them.
	// Surface the subset recorded in the source document's flags here, source-side, whenever
	// the target does not spell those kinds. Callers gate this by watch/target facts, so
	// non-sheet targets stay silent outside `--facts`.
	flag_drop: tape.Facts
	if .Formulas in doc.flags { flag_drop += {.Formula} }
	if .Merged_Cells in doc.flags && .Merge not_in target_facts { flag_drop += {.Merge} }
	if .Styled_Cells in doc.flags && .Style not_in target_facts { flag_drop += {.Style} }
	if .Hidden_Content in doc.flags && .Hidden not_in target_facts { flag_drop += {.Hidden} }
	if .Tables in doc.flags && .Table not_in target_facts { flag_drop += {.Table} }
	if .Defined_Names in doc.flags && .Defined_Name not_in target_facts { flag_drop += {.Defined_Name} }
	if .Auto_Filter in doc.flags && .Auto_Filter not_in target_facts { flag_drop += {.Auto_Filter} }
	cand := doc.present - target_facts
	if cand == {} { return flag_drop }
	if at == tape.ROOT { return cand + flag_drop }
	if int(at) >= len(doc.nodes) || len(doc.facts) == 0 { return flag_drop }
	end := tape.node_after(doc, at)
	lo, hi := 0, len(doc.facts)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if doc.facts[mid].node < at {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for i := lo; i < len(doc.facts); i += 1 {
		f := doc.facts[i]
		if f.node >= end { break }
		if f.kind in cand {
			dropped += {f.kind}
			if dropped == cand { break }
		}
	}
	return dropped + flag_drop
}

@(private)
value_dropped_facts :: proc(v: query.Value, target_facts: tape.Facts, explicit_facts := false) -> (dropped: tape.Facts) {
	if v.kind != .Node && v.kind != .Overlay && v.kind != .Array && v.kind != .Object {
		return {}
	}
	if !explicit_facts && (v.kind == .Node || v.kind == .Overlay) {
		if t := query.type_of(v); t != .Object && t != .Array {
			return {}
		}
	}
	Cursor :: struct { v: query.Value, next_idx: int }
	stack: [64]Cursor = ---
	sp := 1
	stack[0] = {v = v, next_idx = 0}
	visited := 0
	for sp > 0 && visited < 4096 {
		top := &stack[sp - 1]
		cur := top.v
		#partial switch cur.kind {
		case .Node:
			sp -= 1
			visited += 1
			if db := (^query.Doc_Block)(cur.p); db != nil {
				dropped += doc_subtree_dropped_facts(&db.doc, tape.Node_Index(cur.n), target_facts)
			}
		case .Overlay:
			sp -= 1
			visited += 1
			if ov, ov_h, is_ov := query.overlay_handle(cur); is_ov && ov != nil {
				if en, ok := engine.edit_get_node_by_idx(ov, ov_h.idx); ok {
					if ov.base != nil && en.base != tape.NO_NODE {
						dropped += doc_subtree_dropped_facts(ov.base, en.base, target_facts)
					}
					for f in en.facts {
						if f.kind not_in target_facts {
							dropped += {f.kind}
						}
					}
				}
			}
		case .Array:
			items := query.items_of(cur)
			if top.next_idx >= len(items) { sp -= 1; continue }
			child := items[top.next_idx]
			top.next_idx += 1
			visited += 1
			if sp < len(stack) && (child.kind == .Node || child.kind == .Overlay || child.kind == .Array || child.kind == .Object) {
				stack[sp] = {v = child, next_idx = 0}
				sp += 1
			}
		case .Object:
			ents := query.entries_of(cur)
			if top.next_idx >= len(ents) { sp -= 1; continue }
			child := ents[top.next_idx].value
			top.next_idx += 1
			visited += 1
			if sp < len(stack) && (child.kind == .Node || child.kind == .Overlay || child.kind == .Array || child.kind == .Object) {
				stack[sp] = {v = child, next_idx = 0}
				sp += 1
			}
		case:
			sp -= 1
			visited += 1
		}
	}
	return dropped
}

@(private = "file")
emit_doc_direct :: proc(doc: ^tape.Document, to: engine.Spec, wopts: engine.Write_Options, out: ^[dynamic]u8, sink_w: io.Writer, alloc: runtime.Allocator) -> (ok, refused: bool, dropped: tape.Facts, msg: string) {
	saved := len(out) if sink_w.procedure == nil else 0
	dst := sink_w if sink_w.procedure != nil else dyn_bytes_writer(out)
	dr, werr := engine.write_to(dst, doc, to, wopts, alloc)
	if werr != nil {
		if sink_w.procedure == nil { resize(out, saved) }
		if _, is_r := werr.(engine.Write_Refused); is_r { return false, true, {}, "" }
		return false, false, {}, write_error_string_ctx(werr, doc, to, alloc)
	}
	return true, false, dr, ""
}

@(private)
write_value_as_format :: proc(
	h: ^query.Heap,
	v: query.Value,
	to: engine.Spec,
	wopts: engine.Write_Options,
	out: ^[dynamic]u8,
	sink_w: io.Writer,
	max_depth: int,
	alloc: runtime.Allocator,
	no_doc_bypass := false,
	dropped_out: ^tape.Facts = nil,
) -> (bool, string) {
	if !no_doc_bypass {
		entry, found := engine.entry_of_spec(to)
		if found && !entry.tabular {
			if ov, ov_h, is_ov := query.overlay_handle(v); is_ov && ov != nil && ov.base != nil {
				if !ov.dirty {
					if en, ok := engine.edit_get_node_by_idx(ov, ov_h.idx); ok && en.base != tape.NO_NODE {
						lo := wopts
						lo.node = en.base
						if dok, ref, ddr, dmsg := emit_doc_direct(ov.base, to, lo, out, sink_w, alloc); dok || !ref {
							if dok && dropped_out != nil { dropped_out^ += ddr }
							return dok, dmsg
						}
					}
				} else if !wopts.sort_keys && !wopts.ascii && !wopts.jcs && entry.format == ov.base.format {
					eopts := engine.Edit_Options{indent = wopts.indent, tab = wopts.tab}
					if yopts, is_y := wopts.format.(tape.Yaml_Options); is_y {
						eopts.format = yopts
					}
					if cres, cerr := engine.reconcile_edit(h, ov, v, to, eopts, alloc); cerr == nil {
						defer engine.destroy_commit_result(&cres)
						if sink_w.procedure != nil {
							if write_all_to(sink_w, cres.bytes) {
								if dropped_out != nil { dropped_out^ += cres.dropped }
								return true, ""
							}
							return false, strings.clone("writing output failed", alloc)
						}
						append(out, ..cres.bytes)
						if dropped_out != nil { dropped_out^ += cres.dropped }
						return true, ""
					}
				}
			}
			if v.kind == .Node {
				if db := (^query.Doc_Block)(v.p); db != nil {
					lo := wopts
					lo.node = tape.Node_Index(v.n)
					if dok, ref, ddr, dmsg := emit_doc_direct(&db.doc, to, lo, out, sink_w, alloc); dok || !ref {
						if dok && dropped_out != nil { dropped_out^ += ddr }
						return dok, dmsg
					}
				}
			}
		}
	}

	doc, derr := engine.value_to_document(h, v, preserve_bytes = engine.is_binary_spec(to), max_depth = max_depth, double_fmt = jq.jq_double, allocator = alloc)
	if derr != nil {
		return false, write_error_string(derr, alloc)
	}
	defer tape.destroy_document(&doc)
	dst := sink_w if sink_w.procedure != nil else dyn_bytes_writer(out)
	wdr, werr := engine.write_to(dst, &doc, to, wopts, alloc)
	if werr != nil { return false, write_error_string_ctx(werr, &doc, to, alloc) }
	if dropped_out != nil { dropped_out^ += wdr }
	return true, ""
}

@(private)
write_all_to :: proc(w: io.Writer, b: []u8) -> bool {
	for left := b; len(left) > 0; {
		wrote, err := io.write(w, left)
		if err != .None || wrote <= 0 { return false }
		left = left[wrote:]
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
node_pointer_path :: proc(doc: ^tape.Document, target: tape.Node_Index, alloc: runtime.Allocator, root := tape.ROOT) -> (path: string, owned: bool, depth: int) {
	if doc == nil || target == tape.NO_NODE || int(target) >= len(doc.nodes) || int(root) >= len(doc.nodes) {
		return "", false, 0
	}
	if target == root { return "/", false, 0 }
	np: tape.Node_Path
	defer tape.destroy_node_path(&np)
	ok, err := tape.node_path(doc, target, &np, alloc, root = root)
	if err != nil || !ok || len(np.segs) == 0 { return "/", false, 0 }
	sb := strings.builder_make(alloc)
	_, _ = tape.append_node_path_pointer(&sb.buf, &np)
	return strings.to_string(sb), true, len(np.segs)
}

@(private, optimization_mode = "favor_size")
format_non_finite_json_error :: proc(ptr: string, alloc: runtime.Allocator) -> string {
	return fmt.aprintf("%s at %s", engine.NON_FINITE_JSON_MSG, ptr if ptr != "" else "/", allocator = alloc)
}

@(private, optimization_mode = "favor_size")
write_error_string_ctx :: proc(werr: engine.Write_Error, doc: ^tape.Document, to: engine.Spec, alloc: runtime.Allocator, root := tape.ROOT) -> string {
	#partial switch e in werr {
	case engine.Write_Refused:
		path, pown, depth := node_pointer_path(doc, e.node, alloc, root)
		reason := engine.write_refusal_message(e, doc, to, root, depth)
		if path != "" {
			defer if pown { delete(path, alloc) }
			return fmt.aprintf("%s at %s", reason, path, allocator = alloc)
		}
		return strings.clone(reason, alloc)
	case tape.Bad_Option:
		return fmt.aprintf("invalid option: %s", e.option, allocator = alloc)
	case runtime.Allocator_Error:
		return strings.clone("out of memory", alloc)
	case io.Error:
		return fmt.aprintf("I/O error: %v", e, allocator = alloc)
	}
	return strings.clone("write failed", alloc)
}

// Spreadsheet targets drop workbook extras (comments, formulas, merges, styles, hidden, tables, defined names, auto-filters).
@(private)
SHEET_WORKBOOK_EXTRA_FACTS :: tape.Facts{.Comment, .Comment_Inline, .Comment_Foot, .Formula, .Merge, .Style, .Hidden, .Table, .Defined_Name, .Auto_Filter}

@(private = "file")
yaml_skip_leading :: proc "contextless" (b: []u8) -> int {
	i := 0
	if has_utf8_bom(b) { i = 3 }
	for i < len(b) {
		switch b[i] {
		case ' ', '\t', '\r', '\n':
			i += 1
		case '#':
			for i < len(b) && b[i] != '\n' && b[i] != '\r' { i += 1 }
		case:
			return i
		}
	}
	return i
}

@(private)
yaml_is_empty_or_comments :: proc "contextless" (src: []u8) -> bool {
	return yaml_skip_leading(src) >= len(src)
}

// Reports whether YAML bytes already start with a directive (`%...`) or document-start marker (`---`),
// skipping an optional UTF-8 BOM, whitespace, and leading `# ...` comment lines.
@(private)
yaml_has_doc_start :: proc "contextless" (b: []u8) -> bool {
	i := yaml_skip_leading(b)
	if i >= len(b) { return false }
	if b[i] == '%' { return true }
	if i + 3 <= len(b) && b[i] == '-' && b[i + 1] == '-' && b[i + 2] == '-' {
		return i + 3 == len(b) || b[i + 3] == ' ' || b[i + 3] == '\t' || b[i + 3] == '\r' || b[i + 3] == '\n'
	}
	return false
}

// Reports whether YAML bytes end with an explicit document-end marker (`...`), ignoring trailing whitespace/comments.
@(private)
yaml_ends_with_doc_end :: proc(b: []u8) -> bool {
	end := len(b)
	for end > 0 {
		ls := bytes.last_index_byte(b[:end], '\n') + 1
		line := b[ls:end]
		if len(line) > 0 && line[len(line) - 1] == '\r' { line = line[:len(line) - 1] }
		i := 0
		for i < len(line) && (line[i] == ' ' || line[i] == '\t') { i += 1 }
		if i == len(line) || line[i] == '#' {
			if ls == 0 { break }
			end = ls - 1
			continue
		}
		if len(line) >= 3 && line[0] == '.' && line[1] == '.' && line[2] == '.' {
			return len(line) == 3 || line[3] == ' ' || line[3] == '\t'
		}
		return false
	}
	return false
}

@(private)
append_yaml_doc_sep :: proc(out: ^[dynamic]u8, next: []u8, check_end := true) -> runtime.Allocator_Error {
	if len(out^) > 0 && out^[len(out^) - 1] != '\n' {
		append(out, '\n') or_return
	}
	if !yaml_has_doc_start(next) && (!check_end || !yaml_ends_with_doc_end(out^[:])) {
		append(out, "---\n") or_return
	}
	return nil
}

@(private, optimization_mode = "favor_size")
write_error_string :: proc(werr: engine.Write_Error, alloc: runtime.Allocator) -> string {
	return write_error_string_ctx(werr, nil, nil, alloc)
}
