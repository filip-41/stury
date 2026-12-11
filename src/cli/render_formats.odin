package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:math"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"

@(private = "file")
value_date_kind :: proc(h: ^query.Heap, v: query.Value) -> tape.Date_Kind {
	if v.kind == .Node {
		if db := (^query.Doc_Block)(v.p); db != nil {
			return tape.date_kind(&db.doc, tape.Node_Index(v.n))
		}
		return .None
	}
	if !query.value_may_have_facts(v) {
		return .None
	}
	prev_tainted := h.tainted
	defer if h.tainted && !prev_tainted {
		h.tainted = prev_tainted
	}
	tv, st := query.fact_read(h, v, .Tag)
	if h.tainted && !prev_tainted {
		if st == .Ok { query.release(h, tv) }
		return .None
	}
	if st != .Ok {
		query.clear_error(h)
		return .None
	}
	defer query.release(h, tv)
	if !query.is_text(tv) {
		return .None
	}
	tag := query.text_of(tv)
	for dk in tape.Date_Kind.Datetime ..= tape.Date_Kind.Local_Time {
		if tag == tape.DATE_NAMES[dk] {
			return dk
		}
	}
	return .None
}

// Unified iterative walker emitting tokens from `root` to `sink`.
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
			dk := value_date_kind(h, v) if take_date != nil else .None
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
					if math.is_nan(v.f) {
						nf_text = "NaN"
					} else if math.is_inf(v.f, 1) {
						nf_text = "Infinity"
					} else if math.is_inf(v.f, -1) {
						nf_text = "-Infinity"
					}
				} else if v.kind == .Node || v.kind == .Overlay {
					nv, nst := query.number_of(h, v)
					if nst != .Ok { return false }
					if nv.kind == .Double {
						if math.is_nan(nv.f) {
							nf_text = "NaN"
						} else if math.is_inf(nv.f, 1) {
							nf_text = "Infinity"
						} else if math.is_inf(nv.f, -1) {
							nf_text = "-Infinity"
						}
					}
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
				if ns != .Ok {
					for item in ch^ { query.release(h, item.k); query.release(h, item.v) }
					clear(ch)
					return false
				}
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

write_table_row :: proc(h: ^query.Heap, v: query.Value, tw: ^engine.Dsv_Writer, rs: ^Render_Scratch = nil) -> (bool, engine.Write_Error) {
	s := Tab_Sink{tw = tw}
	ok := value_emit_tokens(h, v, &s, table_writer_sink, rs)
	return ok, s.err
}

// Unified streaming collector for `--to table` and `--to markdown`.
Render_Table_Writer :: struct {
	kind:      Output_Render,
	sort_keys: bool,
	compact:   bool,
	no_header: bool,
	tokens:    engine.Write_Token_Tape,
	count:     u64,
	failed:    bool,
	err:       engine.Write_Error,
	sink:      io.Writer,
	allocator: runtime.Allocator,
}

render_table_writer_start :: proc(rtw: ^Render_Table_Writer, kind: Output_Render, o: ^Options, sink_w: io.Writer, alloc: runtime.Allocator) -> bool {
	rtw^ = {kind = kind, sort_keys = o.sort_keys, compact = o.compact, no_header = o.dsv_out.no_header, sink = sink_w, allocator = alloc}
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

render_table_writer_value :: proc(rtw: ^Render_Table_Writer, h: ^query.Heap, v: query.Value, rs: ^Render_Scratch = nil) -> bool {
	return token_tape_emit_value(&rtw.tokens, &rtw.err, &rtw.failed, &rtw.count, h, v, rs)
}

render_table_writer_drop :: proc(rtw: ^Render_Table_Writer) {
	if rtw == nil { return }
	engine.token_tape_drop(&rtw.tokens)
	rtw^ = {}
}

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
	werr := write_doc_render_to(rtw.sink, &doc, rtw.kind, {node = root, sort_keys = rtw.sort_keys, compact = rtw.compact, no_header = rtw.no_header}, rtw.allocator)
	if werr != nil {
		if _, is_io := werr.(io.Error); !is_io {
			return werr, write_error_string_ctx(werr, &doc, nil, rtw.allocator, root)
		}
	}
	return werr, ""
}

// Unified streaming collector for `--to parquet`, `--to arrow`, and `--to arrow:stream`.
// Buffers emitted values into a single array tape (unwrapping a single top-level array without double-wrapping)
// and emits the columnar file once on finish so errors never leak partial binary bytes to stdout.
Columnar_Writer :: struct {
	to_spec:         engine.Spec,
	write_opts:      engine.Write_Options,
	tokens:          engine.Write_Token_Tape,
	count:           u64,
	allow_raw_bytes: bool,
	allow_dates:     bool,
	has_dates:       bool,
	failed:          bool,
	err:             engine.Write_Error,
	sink:            io.Writer,
	allocator:       runtime.Allocator,
}

columnar_writer_start :: proc(cw: ^Columnar_Writer, to_spec: engine.Spec, wopts: engine.Write_Options, max_depth: int, sink_w: io.Writer, alloc: runtime.Allocator) -> bool {
	cw^ = {to_spec = to_spec, write_opts = wopts, sink = sink_w, allocator = alloc}
	if err := engine.token_tape_start(&cw.tokens, true, max_depth, alloc); err != nil {
		cw.err = err
		return false
	}
	if te, tok := engine.entry_of_spec(to_spec); tok && (te.family == .Parquet || te.family == .Arrow) {
		cw.tokens.allow_nonfinite = true
		cw.allow_raw_bytes = true
		cw.allow_dates = true
	}
	return true
}

columnar_writer_value :: proc(cw: ^Columnar_Writer, h: ^query.Heap, v: query.Value, rs: ^Render_Scratch = nil) -> bool {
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

columnar_writer_drop :: proc(cw: ^Columnar_Writer) {
	if cw == nil { return }
	engine.token_tape_drop(&cw.tokens)
	cw^ = {}
}

columnar_writer_end :: proc(cw: ^Columnar_Writer) -> (err: engine.Write_Error, msg: string) {
	if cw == nil { return nil, "" }
	defer columnar_writer_drop(cw)
	if cw.failed { return nil, "" }
	if !engine.token_tape_done(&cw.tokens) {
		return engine.Write_Refused{tape.Node_Index(cw.tokens.seq.taken), .Malformed}, ""
	}
	doc, derr := engine.token_tape_document(&cw.tokens)
	if derr != nil { return derr, "" }
	if cw.has_dates {
		doc.flags += {.Dates}
	}
	wopts := cw.write_opts
	wopts.node = tape.Node_Index(1) if cw.count == 1 else tape.ROOT
	_, werr := engine.write_to(cw.sink, &doc, cw.to_spec, wopts, cw.allocator)
	if werr != nil {
		if _, is_io := werr.(io.Error); !is_io {
			return werr, write_error_string_ctx(werr, &doc, cw.to_spec, cw.allocator, wopts.node)
		}
		return werr, ""
	}
	if te, tok := engine.entry_of_spec(cw.to_spec); tok && !te.binary && wopts.indent == 0 && !wopts.tab {
		nl := [1]u8{'\n'}
		if !write_all_to(cw.sink, nl[:]) {
			return io.Error.Short_Write, ""
		}
	}
	return nil, ""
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
	if o.diff_facts {
		return src_facts - tf
	}
	if o.raw || o.join || o.raw0 || .Attribute in tf {
		return {}
	}
	return {.Attribute} if .Attribute in src_facts else {}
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
		maybe_write_dropped_facts(o, nil, stderr_w, disp, dr)
	}
}

@(private = "file")
doc_subtree_dropped_facts :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, target_facts: tape.Facts) -> (dropped: tape.Facts) {
	if doc == nil { return {} }
	cand := doc.present - target_facts
	if cand == {} { return {} }
	if at == tape.ROOT { return cand }
	if int(at) >= len(doc.nodes) || len(doc.facts) == 0 { return {} }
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
	return dropped
}

@(private)
value_dropped_facts :: proc(h: ^query.Heap, v: query.Value, target_facts: tape.Facts, explicit_facts := false) -> (dropped: tape.Facts) {
	_ = h
	if v.kind != .Node && v.kind != .Overlay && v.kind != .Array && v.kind != .Object {
		return {}
	}
	if !explicit_facts && (v.kind == .Node || v.kind == .Overlay) {
		if t := query.type_of(v); t != .Object && t != .Array {
			return {}
		}
	}
	stack: [64]query.Value = ---
	sp := 1
	stack[0] = v
	visited := 0
	for sp > 0 && visited < 4096 {
		sp -= 1
		cur := stack[sp]
		visited += 1
		#partial switch cur.kind {
		case .Node:
			if db := (^query.Doc_Block)(cur.p); db != nil {
				dropped += doc_subtree_dropped_facts(&db.doc, tape.Node_Index(cur.n), target_facts)
			}
		case .Overlay:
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
			for item in query.items_of(cur) {
				if sp < len(stack) {
					stack[sp] = item
					sp += 1
				}
			}
		case .Object:
			for ent in query.entries_of(cur) {
				if sp < len(stack) {
					stack[sp] = ent.value
					sp += 1
				}
			}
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
	rkind := Output_Render.None
	if to == nil && len(wopts.header) == 1 {
		rkind = .Table if wopts.header[0] == "table" else .Markdown if wopts.header[0] == "markdown" else .None
	}
	if rkind == .None && !no_doc_bypass {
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
				} else if !wopts.sort_keys && !wopts.ascii && entry.format == ov.base.format {
					yopts, _ := wopts.format.(tape.Yaml_Options)
					if cres, cerr := engine.reconcile_edit(h, ov, v, to, {indent = wopts.indent, tab = wopts.tab}, alloc, yopts); cerr == nil {
						defer engine.destroy_commit_result(&cres)
						if sink_w.procedure != nil {
							if write_all_to(sink_w, cres.bytes) { return true, "" }
							return false, strings.clone("writing output failed", alloc)
						}
						append(out, ..cres.bytes)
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

	preserve_bytes := rkind == .None && engine.is_binary_spec(to)
	doc, derr := engine.value_to_document(h, v, preserve_bytes = preserve_bytes, max_depth = max_depth, double_fmt = jq.jq_double, allocator = alloc)
	if derr != nil {
		return false, write_error_string(derr, alloc)
	}
	defer tape.destroy_document(&doc)
	dst := sink_w if sink_w.procedure != nil else dyn_bytes_writer(out)
	wdr: tape.Facts
	werr: engine.Write_Error
	if rkind != .None {
		werr = write_doc_render_to(dst, &doc, rkind, {sort_keys = wopts.sort_keys, compact = wopts.indent == 0, no_header = wopts.grow_header}, alloc)
		if werr == nil { wdr = doc_fact_kinds(&doc) }
	} else {
		wdr, werr = engine.write_to(dst, &doc, to, wopts, alloc)
	}
	if werr != nil { return false, write_error_string_ctx(werr, &doc, to, alloc) }
	if dropped_out != nil { dropped_out^ += wdr }
	return true, ""
}

write_all_to :: proc(w: io.Writer, b: []u8) -> bool {
	for left := b; len(left) > 0; {
		wrote, err := io.write(w, left)
		if err != .None || wrote <= 0 { return false }
		left = left[wrote:]
	}
	return true
}

@(private)
append_pointer_seg :: proc(sb: ^strings.Builder, seg: string) -> bool {
	if _, err := strings.write_byte(sb, '/'); err != nil { return false }
	for i := 0; i < len(seg); i += 1 {
		switch seg[i] {
		case '~': if _, err := strings.write_string(sb, "~0"); err != nil { return false }
		case '/': if _, err := strings.write_string(sb, "~1"); err != nil { return false }
		case:     if _, err := strings.write_byte(sb, seg[i]); err != nil { return false }
		}
	}
	return true
}

@(private = "file")
append_doc_key_seg :: proc(sb: ^strings.Builder, doc: ^tape.Document, r: tape.Reader, it: ^tape.Children, ck: tape.Node_Index, alloc: runtime.Allocator) -> bool {
	tok: tape.Token
	if ck != tape.NO_NODE {
		tok = doc.nodes[ck]
	} else if it.keys_n != 0 {
		tok = tape.cell_key(r, it^)
	} else {
		return false
	}
	stack: [128]u8
	txt, owned, st := tape.decode_text(doc, tok, stack[:], alloc)
	defer if owned != nil { delete(owned, alloc) }
	return st == .Ok && append_pointer_seg(sb, txt)
}

@(private = "file")
node_pointer_path :: proc(doc: ^tape.Document, target: tape.Node_Index, alloc: runtime.Allocator, root := tape.ROOT) -> (path: string, owned: bool, depth: int) {
	if doc == nil || target == tape.NO_NODE || int(target) >= len(doc.nodes) || int(root) >= len(doc.nodes) {
		return "", false, 0
	}
	if target == root {
		return "/", false, 0
	}
	sb := strings.builder_make(alloc)
	r := tape.Reader{doc = doc}
	cur := root
	for cur != target && int(cur) < len(doc.nodes) {
		n := doc.nodes[cur]
		if n.kind != .Array && n.kind != .Object { break }
		it, _, cerr := tape.children(r, cur, alloc)
		if cerr != nil { break }
		found := false
		idx := 0
		for {
			ck, cv, p := tape.next_child(r, &it, .All)
			if p != .Found { break }
			if ck == target {
				if n.kind == .Object {
					_ = append_doc_key_seg(&sb, doc, r, &it, ck, alloc)
				}
				found = true
				cur = target
				depth += 1
				break
			}
			after := tape.node_after(doc, cv)
			if cv <= target && target < after {
				if n.kind == .Object {
					if !append_doc_key_seg(&sb, doc, r, &it, ck, alloc) {
						fmt.sbprintf(&sb, "/%d", idx)
					}
				} else {
					fmt.sbprintf(&sb, "/%d", idx)
				}
				cur = cv
				found = true
				depth += 1
				break
			}
			idx += 1
		}
		tape.destroy_children(&it)
		if !found { break }
	}
	if strings.builder_len(sb) == 0 {
		strings.builder_destroy(&sb)
		return "/", false, 0
	}
	return strings.to_string(sb), true, depth
}

NON_FINITE_JSON_MSG :: "non-finite number cannot be spelled in JSON"

@(private)
format_non_finite_json_error :: proc(ptr: string, alloc: runtime.Allocator) -> string {
	return fmt.aprintf("%s at %s", NON_FINITE_JSON_MSG, ptr if ptr != "" else "/", allocator = alloc)
}

@(private = "file")
refusal_reason_text :: proc(e: engine.Write_Refused, doc: ^tape.Document, to: engine.Spec, root := tape.ROOT, depth := 0) -> string {
	msgs := [engine.Write_Refusal]string{
		.No_Spelling = "value cannot be spelled in target format",
		.Not_A_Table = "target format requires an array of table rows",
		.Row_Keys    = "row keys do not match table header",
		.Partial     = "cannot write partial value",
		.Malformed   = "malformed output sequence",
	}
	has_node := doc != nil && e.node != tape.NO_NODE && int(e.node) < len(doc.nodes)
	if e.why == .Not_A_Table && has_node {
		nk := doc.nodes[e.node].kind
		if depth >= 2 && (nk == .Array || nk == .Object) {
			return "nested array or object cannot be spelled as a table cell"
		}
		return msgs[e.why]
	}
	if e.why != .No_Spelling || !has_node || to == nil {
		return msgs[e.why]
	}
	te, ok := engine.entry_of_spec(to)
	if !ok { return msgs[e.why] }
	nk := doc.nodes[e.node].kind
	switch te.family {
	case .Toml:
		if e.node == root && nk != .Object { return "TOML root must be an object" }
		if nk == .Null { return "TOML does not support null values" }
		if nk == .Number { return "number cannot be represented in TOML" }
		if nk == .String { return "string cannot be represented in TOML" }
	case .Xml:
		if e.node == root { return "XML requires a single-key root object (or pass --root NAME)" }
		if nk == .Null { return "null cannot be spelled in XML" }
		if nk == .String {
			if doc.nodes[e.node].role == .Key {
				kbuf: [256]u8 = ---
				if ktext, kok := tape.node_text(doc, e.node, kbuf[:]); kok {
					if colon := strings.index_byte(ktext, ':'); colon > 0 && colon + 1 < len(ktext) {
						pfx := ktext[:colon]
						if pfx != "xml" && pfx != "xmlns" {
							return "XML namespace prefix has no xmlns binding (namespace declarations are lost when converting through non-XML formats)"
						}
					}
				}
			}
			return "invalid XML name or character"
		}
	case .Html:
		if e.node == root && nk != .Object { return "HTML requires a root object" }
	case .Json:
		if nk == .Number { return NON_FINITE_JSON_MSG }
		if nk == .String { return "invalid UTF-8 string cannot be spelled in JSON" }
	case .Yaml:
		if nk == .Number { return "number cannot be spelled in target YAML dialect" }
		if nk == .True || nk == .False || nk == .Null { return "non-string scalar cannot be spelled in target YAML dialect" }
	case .Dsv:
		if nk == .Null { return "lone null cell cannot be spelled in delimited format" }
		if nk == .String { return "cell contains characters unspellable in target delimited format" }
	case .Sheet:
		if depth >= 2 && (nk == .Array || nk == .Object) {
			return "nested array or object cannot be spelled as a table cell"
		}
	case .Parquet:
		if e.node == root && (nk == .Array || nk == .Object) {
			return "Parquet requires at least one column (cannot infer schema from empty input)"
		}
	case .Arrow:
		if e.node == root && (nk == .Array || nk == .Object) {
			return "Arrow requires at least one column (cannot infer schema from empty input)"
		}
	case .Dotenv:
		if e.node == root && nk != .Object { return "dotenv root must be an object" }
		if e.node != root && (nk == .Array || nk == .Object) { return "dotenv supports flat scalar key-value pairs only" }
		if ((nk == .String || nk == .Plain) && doc.nodes[e.node].role == .Key) || (e.node == root && nk == .Object) {
			return "invalid dotenv variable name"
		}
		if nk == .Number { return "non-finite number cannot be represented in dotenv" }
	case .Ini:
		if e.node == root && nk != .Object { return "INI root must be an object" }
		if e.node != root && nk == .Object { return "INI sections cannot contain nested objects" }
		if nk == .Array || nk == .Null { return "INI does not support arrays or null values" }
		if nk == .String || nk == .Plain { return "invalid INI key, section name, or UTF-8 string" }
		if nk == .Number { return "non-finite number cannot be represented in INI" }
	case .Hcl:
		if e.node == root && nk != .Object { return "HCL root must be an object" }
		if (nk == .String || nk == .Plain) && doc.nodes[e.node].role == .Key { return "invalid or duplicate HCL key" }
		if nk == .Number { return "non-finite number cannot be represented in HCL" }
	case .Cbor, .Msgpack:
	}
	return msgs[e.why]
}

write_error_string_ctx :: proc(werr: engine.Write_Error, doc: ^tape.Document, to: engine.Spec, alloc: runtime.Allocator, root := tape.ROOT) -> string {
	#partial switch e in werr {
	case engine.Write_Refused:
		path, pown, depth := node_pointer_path(doc, e.node, alloc, root)
		reason := refusal_reason_text(e, doc, to, root, depth)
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

write_error_string :: proc(werr: engine.Write_Error, alloc: runtime.Allocator) -> string {
	return write_error_string_ctx(werr, nil, nil, alloc)
}
