package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"

// Unified iterative walker emitting tokens from `root` to `sink`.
value_emit_tokens :: proc(
	h: ^query.Heap,
	root: query.Value,
	sink: rawptr,
	take: proc(sink: rawptr, kind: engine.Write_Token_Kind, text: string) -> engine.Write_Error,
	rs: ^Render_Scratch = nil,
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
		case .String:        if take(sink, .String, query.text_of(v)) != nil { return false }
		case .Bytes:
			b64, bst := query.encode_base(h, string(query.bytes_of(v)), .Base64, true)
			if bst != .Ok { return false }
			defer query.release(h, b64)
			if take(sink, .String, query.text_of(b64)) != nil { return false }
		case .Number:
			clear(num_buf)
			if query.write_json(h, num_buf, v, {double = jq_double}) != .Ok || take(sink, .Number, string(num_buf[:])) != nil {
				return false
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

render_table_writer_value :: proc(rtw: ^Render_Table_Writer, h: ^query.Heap, v: query.Value, rs: ^Render_Scratch = nil) -> bool {
	if rtw.failed { return false }
	sink :: proc(s: rawptr, kind: engine.Write_Token_Kind, text: string) -> engine.Write_Error {
		r := (^Render_Table_Writer)(s)
		err := engine.token_tape_take(&r.tokens, kind, text)
		if err != nil { r.err = err }
		return err
	}
	if !value_emit_tokens(h, v, rtw, sink, rs) {
		rtw.failed = true
		return false
	}
	rtw.count += 1
	return true
}

render_table_writer_drop :: proc(rtw: ^Render_Table_Writer) {
	if rtw == nil { return }
	engine.token_tape_drop(&rtw.tokens)
	rtw^ = {}
}

render_table_writer_end :: proc(rtw: ^Render_Table_Writer) -> engine.Write_Error {
	if rtw == nil { return nil }
	defer render_table_writer_drop(rtw)
	if rtw.failed || rtw.count == 0 { return nil }
	if !engine.token_tape_done(&rtw.tokens) {
		return engine.Write_Refused{tape.Node_Index(rtw.tokens.seq.taken), .Malformed}
	}
	doc := engine.token_tape_document(&rtw.tokens) or_return
	return write_doc_render_to(rtw.sink, &doc, rtw.kind, rtw.sort_keys, rtw.compact, rtw.no_header, tape.Node_Index(1) if rtw.count == 1 else tape.ROOT, rtw.allocator)
}

@(private = "file")
emit_doc_direct :: proc(doc: ^tape.Document, to: engine.Spec, wopts: engine.Write_Options, out: ^[dynamic]u8, sink_w: io.Writer, alloc: runtime.Allocator) -> (ok, refused: bool, msg: string) {
	if sink_w.procedure != nil {
		_, werr := engine.write_to(sink_w, doc, to, wopts, alloc)
		if werr == nil { return true, false, "" }
		if _, is_r := werr.(engine.Write_Refused); is_r { return false, true, "" }
		return false, false, write_error_string(werr, alloc)
	}
	text, _, werr := engine.write(doc, to, wopts, alloc)
	if werr == nil {
		defer delete(text, alloc)
		append(out, ..text)
		return true, false, ""
	}
	if _, is_r := werr.(engine.Write_Refused); is_r { return false, true, "" }
	return false, false, write_error_string(werr, alloc)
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
) -> (bool, string) {
	rkind := Output_Render.None
	if to == nil && len(wopts.header) == 1 {
		rkind = .Table if wopts.header[0] == "table" else .Markdown if wopts.header[0] == "markdown" else .None
	}
	if rkind == .None {
		entry, found := engine.entry_of_spec(to)
		if found && !entry.tabular {
			ov_ob := (^query.Overlay_Block)(v.p) if v.kind == .Overlay else (^query.Overlay_Block)(h.write_fact_data)
			if ov_ob != nil && ov_ob.ov != nil && ov_ob.ov.base != nil {
				if v.kind == .Overlay && !ov_ob.ov.dirty && ov_ob.doc_block != nil {
					if en, ok := engine.edit_get_node_by_idx(ov_ob.ov, v.n); ok && en.base != tape.NO_NODE {
						lo := wopts
						lo.node = en.base
						if dok, ref, dmsg := emit_doc_direct(&ov_ob.doc_block.doc, to, lo, out, sink_w, alloc); dok || !ref {
							return dok, dmsg
						}
					}
				} else if !wopts.sort_keys && !wopts.ascii && entry.format == ov_ob.ov.base.format && (ov_ob.ov.dirty || v.kind == .Overlay) {
					yopts, _ := wopts.format.(tape.Yaml_Options)
					if cres, cerr := engine.reconcile_edit(h, ov_ob.ov, v, to, {indent = wopts.indent, tab = wopts.tab}, alloc, yopts); cerr == nil {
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
					if dok, ref, dmsg := emit_doc_direct(&db.doc, to, lo, out, sink_w, alloc); dok || !ref {
						return dok, dmsg
					}
				}
			}
		}
	}

	preserve_bytes := rkind == .None && engine.is_binary_spec(to)
	doc, derr := engine.value_to_document(h, v, preserve_bytes = preserve_bytes, max_depth = max_depth, double_fmt = jq_double, allocator = alloc)
	if derr != nil {
		return false, write_error_string(derr, alloc)
	}
	defer tape.destroy_document(&doc)
	if rkind != .None {
		if sink_w.procedure != nil {
			if werr := write_doc_render_to(sink_w, &doc, rkind, wopts.sort_keys, wopts.indent == 0, wopts.grow_header, tape.ROOT, alloc); werr != nil {
				return false, write_error_string(werr, alloc)
			}
			return true, ""
		}
		text, werr := write_doc_render(&doc, rkind, wopts.sort_keys, wopts.indent == 0, wopts.grow_header, tape.ROOT, alloc)
		if werr != nil { return false, write_error_string(werr, alloc) }
		defer delete(text, alloc)
		append(out, ..text)
		return true, ""
	}
	if sink_w.procedure != nil {
		if _, werr := engine.write_to(sink_w, &doc, to, wopts, alloc); werr != nil {
			return false, write_error_string(werr, alloc)
		}
		return true, ""
	}
	text, _, werr := engine.write(&doc, to, wopts, alloc)
	if werr != nil { return false, write_error_string(werr, alloc) }
	defer delete(text, alloc)
	append(out, ..text)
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

write_error_string :: proc(werr: engine.Write_Error, alloc: runtime.Allocator) -> string {
	#partial switch e in werr {
	case engine.Write_Refused:
		msgs := [engine.Write_Refusal]string{
			.No_Spelling = "value cannot be spelled in target format",
			.Not_A_Table = "target format requires an array of table rows",
			.Row_Keys    = "row keys do not match table header",
			.Partial     = "cannot write partial value",
			.Malformed   = "malformed output sequence",
		}
		return strings.clone(msgs[e.why], alloc)
	case tape.Bad_Option:
		return fmt.aprintf("invalid option: %s", e.option, allocator = alloc)
	case runtime.Allocator_Error:
		return strings.clone("out of memory", alloc)
	case io.Error:
		return fmt.aprintf("I/O error: %v", e, allocator = alloc)
	}
	return strings.clone("write failed", alloc)
}
