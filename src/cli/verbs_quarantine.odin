package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"
import "stury:stury"

// `--quarantine` JSONL writer.

@(private)
Quarantine_Writer :: struct {
	file:         ^os.File,
	close_file:   bool,
	active:       bool,
	write_failed: bool,
	redact:       bool,
	path:         string,
}

@(private = "file")
REDACTED_RECORD_FALLBACK :: "[REDACTED: unable to redact record]"

@(private)
MAX_QUARANTINE_TEXT_BYTES :: 64 * 1024

@(private, optimization_mode = "favor_size")
quarantine_open :: proc(qw: ^Quarantine_Writer, path: string, stderr_w: io.Writer, redact := false) -> bool {
	if path == "-" {
		if stderr_w.procedure != nil {
			fmt.wprintln(stderr_w, "stury: error: --quarantine requires a file path (use /dev/stderr to stream to stderr), not '-'")
		}
		qw^ = {}
		return false
	}
	if path == "/dev/stdout" || path == "/dev/stderr" {
		qw^ = {file = os.stdout if path == "/dev/stdout" else os.stderr, active = true, redact = redact, path = path}
		return true
	}
	f, err := os.open(path, {.Write, .Create}, {.Read_User, .Write_User, .Read_Group, .Read_Other})
	if err == nil {
		if err = os.truncate(f, 0); err != nil {
			os.close(f)
		}
	}
	if err != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not open file %s: %s\n", path, os.error_string(err))
		}
		qw^ = {}
		return false
	}
	qw^ = {file = f, close_file = true, active = true, redact = redact, path = path}
	return true
}

@(private, optimization_mode = "favor_size")
quarantine_close :: proc(qw: ^Quarantine_Writer, stderr_w: io.Writer) {
	if qw == nil || !qw.active { return }
	if qw.close_file {
		if ferr := os.flush(qw.file); ferr != nil {
			qw.write_failed = true
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not write file %s: %s\n", qw.path, os.error_string(ferr))
			}
		}
		if cerr := os.close(qw.file); cerr != nil && !qw.write_failed {
			qw.write_failed = true
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not write file %s: %s\n", qw.path, os.error_string(cerr))
			}
		}
	}
	qw.active, qw.file, qw.close_file = false, nil, false
}

@(private, optimization_mode = "favor_size")
schema_problem_pointer :: proc(ce: engine.Check_Error, mk: model.Error_Kind, alloc: runtime.Allocator) -> (ptr: string, owned, ok: bool) {
	if mk == .Missing_Field && ce.expected != "" {
		joined, jok := append_json_pointer_token(ce.instance_location, ce.expected, alloc)
		return joined, jok, jok
	}
	return ce.instance_location, false, true
}

@(private, optimization_mode = "favor_size")
schema_error_msg_for :: proc(
	ce: engine.Check_Error,
	mk: model.Error_Kind,
	ptr: string,
	redact_paths: []string,
	alloc: runtime.Allocator,
) -> (msg: string, ok: bool) {
	if len(redact_paths) > 0 && model.redact_pointer_matches(ptr, redact_paths) {
		m, merr := model.entry_message(model.Error_Entry{kind = mk, at = ce.at, pointer = ptr}, alloc, model.Problem_Opts{redact_paths = redact_paths})
		return m, merr == nil
	}
	m, merr := schema.error_message(ce, alloc)
	return m, merr == nil
}

@(private = "file", optimization_mode = "favor_size")
quarantine_format_at :: proc(
	display: string,
	is_binary: bool,
	psrc: []u8,
	place_off: u64,
	err_at: u64,
	line_offset, col_offset: i64,
	lidx: ^tape.Line_Index,
	default_line1: bool,
	alloc: runtime.Allocator,
) -> (at_str: string, owned: bool) {
	if is_binary {
		if !default_line1 { return display, false }
		off := place_off + (err_at if err_at != tape.NO_BYTE else 0)
		return fmt.aprintf("%s:byte %d", display, off, allocator = alloc), true
	}
	if err_at == tape.NO_BYTE {
		if !default_line1 { return display, false }
		return fmt.aprintf("%s:%d:%d", display, 1 + line_offset, 1 + col_offset, allocator = alloc), true
	}
	local_lidx: tape.Line_Index
	use_lidx := ensure_line_index(lidx, &local_lidx, alloc)
	defer if lidx == nil { tape.destroy_line_index(&local_lidx) }
	pl := tape.offset_place(psrc, use_lidx, min(place_off + err_at, u64(len(psrc))), 0, 1, alloc)
	col := i64(pl.col) + (col_offset if pl.line == 1 else 0)
	return fmt.aprintf("%s:%d:%d", display, i64(pl.line) + line_offset, col, allocator = alloc), true
}

@(private = "file", optimization_mode = "favor_size")
quarantine_begin_entry :: proc(tt: ^engine.Write_Token_Tape, rec_no: i64, at_str: string, text: []u8, title, status: string, alloc: runtime.Allocator) -> bool {
	if engine.token_tape_start(tt, false, 0, alloc) != nil { return false }
	truncated := len(text) > MAX_QUARANTINE_TEXT_BYTES
	capped := text
	if truncated {
		cut := MAX_QUARANTINE_TEXT_BYTES
		for cut > 0 && cut > MAX_QUARANTINE_TEXT_BYTES - 4 && (text[cut] & 0xc0) == 0x80 {
			cut -= 1
		}
		capped = text[:cut]
	}
	safe_text, safe_owned := sanitize_utf8_text(capped, alloc)
	defer if safe_owned { delete(safe_text, alloc) }
	ok := tt_open(tt, .Object) &&
		tt_kv_int(tt, "record", rec_no) &&
		tt_kv_safe(tt, "at", at_str, alloc) &&
		tt_kv(tt, "text", .String, safe_text)
	if ok && truncated {
		ok = tt_kv(tt, "truncated", .True, "")
	}
	return ok &&
		tt_key_open(tt, "problem", .Object) &&
		tt_kv(tt, "title", .String, title) &&
		tt_kv(tt, "status", .Number, status) &&
		tt_key_open(tt, "errors", .Array)
}

@(private = "file", optimization_mode = "favor_size")
quarantine_write_line :: proc(qw: ^Quarantine_Writer, line: []u8) -> bool {
	if write_all_os_file(qw.file, line) != nil {
		qw.write_failed = true
		return false
	}
	return true
}

@(private = "file")
Quarantine_Err_Fn :: #type proc(tt: ^engine.Write_Token_Tape, ctx: rawptr, alloc: runtime.Allocator) -> bool

@(private = "file", optimization_mode = "favor_size")
quarantine_build_line :: proc(
	rec_no: i64, at_str: string, rec_text: []u8, title, status: string,
	ctx: rawptr, write_errors: Quarantine_Err_Fn, alloc: runtime.Allocator,
) -> (line: []u8, ok: bool) {
	tt: engine.Write_Token_Tape
	if !quarantine_begin_entry(&tt, rec_no, at_str, rec_text, title, status, alloc) {
		engine.token_tape_drop(&tt)
		return nil, false
	}
	defer engine.token_tape_drop(&tt)
	if !write_errors(&tt, ctx, alloc) || !tt_close(&tt) || !tt_close(&tt) || !tt_close(&tt) {
		return nil, false
	}
	return tt_to_json_bytes(&tt, 0, alloc)
}

@(private = "file", optimization_mode = "favor_size")
quarantine_emit :: proc(
	qw: ^Quarantine_Writer, rec_no: i64, display: string, first_at: u64,
	src: []u8, sp: engine.Spec, ro: tape.Options,
	place_src: []u8, place_off: u64, redact_paths: []string,
	line_offset, col_offset: i64, lidx: ^tape.Line_Index,
	ctx: rawptr, write_errors: Quarantine_Err_Fn, alloc: runtime.Allocator,
) -> bool {
	if qw == nil || !qw.active || qw.write_failed { return false }
	psrc := place_src if len(place_src) > 0 else src
	e, _ := engine.entry_of_spec(sp)
	at_str, at_owned := quarantine_format_at(display, e.binary, psrc, place_off, first_at, line_offset, col_offset, lidx, default_line1 = true, alloc = alloc)
	defer if at_owned { delete(at_str, alloc) }
	rec_text, rec_owned, rec_ok := redact_record_bytes(src, sp, ro, redact_paths, alloc)
	defer if rec_owned { delete(rec_text, alloc) }
	if !rec_ok { rec_text = transmute([]u8)string(REDACTED_RECORD_FALLBACK) }
	line, lok := quarantine_build_line(rec_no, at_str, rec_text, "Invalid input", "422", ctx, write_errors, alloc)
	if !lok { qw.write_failed = true; return false }
	defer delete(line, alloc)
	return quarantine_write_line(qw, line)
}

@(private = "file", optimization_mode = "favor_size")
quarantine_err_obj :: proc(tt: ^engine.Write_Token_Tape, ptr, code, msg: string, alloc: runtime.Allocator) -> bool {
	return tt_open(tt, .Object) &&
		tt_kv_safe(tt, "pointer", ptr, alloc) &&
		tt_kv(tt, "code", .String, code) &&
		tt_kv_safe(tt, "message", msg, alloc) &&
		tt_close(tt)
}

// Formats a structured bad-record envelope (`{"record":N,"at":...,"text":...,"problem":...}\n`)
// into an owned `[]u8` slice for `--quarantine`.
@(private, optimization_mode = "favor_size")
quarantine_format_bad_line :: proc(
	rec_no: i64,
	display: string,
	err: tape.Error,
	text: []u8,
	sp: engine.Spec,
	alloc: runtime.Allocator,
	redact := false,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	lidx: ^tape.Line_Index = nil,
) -> (line: []u8, ok: bool) {
	e, _ := engine.entry_of_spec(sp)
	psrc := place_src if len(place_src) > 0 else text
	msg_src := text if place_off > 0 else psrc
	err_buf: [512]u8
	ex, is_ex := err.(tape.Exceeded)
	msg := exceeded_message(err_buf[:], ex.kind) if is_ex else tape.error_message(err_buf[:], err, msg_src, e.format)
	err_at := tape.NO_BYTE
	if f, is_f := err.(tape.Fault); is_f {
		err_at = f.at
	} else if is_ex {
		err_at = ex.at
	}
	at_str, at_owned := quarantine_format_at(display, e.binary, psrc, place_off, err_at, line_offset, col_offset, lidx, default_line1 = false, alloc = alloc)
	defer if at_owned { delete(at_str, alloc) }

	Bad_Ctx :: struct { code, msg: string }
	bctx := Bad_Ctx{code = "budget" if is_ex else "walk", msg = msg if msg != "" else "parse error"}
	emit_raw := transmute([]u8)string(REDACTED_RECORD_FALLBACK) if redact else text
	return quarantine_build_line(rec_no, at_str, emit_raw, "Budget exceeded" if is_ex else "Bad record", "400", &bctx, proc(tt: ^engine.Write_Token_Tape, raw: rawptr, alloc: runtime.Allocator) -> bool {
		c := (^Bad_Ctx)(raw)
		return quarantine_err_obj(tt, "", c.code, c.msg, alloc)
	}, alloc)
}

@(private, optimization_mode = "favor_size")
quarantine_write_bad :: proc(
	qw: ^Quarantine_Writer,
	rec_no: i64,
	display: string,
	err: tape.Error,
	text: []u8,
	sp: engine.Spec,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	lidx: ^tape.Line_Index = nil,
) -> bool {
	if qw == nil || !qw.active || qw.write_failed { return false }
	line, ok := quarantine_format_bad_line(rec_no, display, err, text, sp, alloc, redact = qw.redact, place_src = place_src, place_off = place_off, line_offset = line_offset, col_offset = col_offset, lidx = lidx)
	if !ok {
		qw.write_failed = true
		return false
	}
	defer delete(line, alloc)
	return quarantine_write_line(qw, line)
}

@(private = "file", optimization_mode = "favor_size")
append_json_pointer_token :: proc(base, token: string, alloc: runtime.Allocator) -> (string, bool) {
	sb := strings.builder_make(0, len(base) + len(token) + 4, alloc)
	if _, err := strings.write_string(&sb, base); err != nil || tape.append_pointer_seg(&sb.buf, token) != nil {
		strings.builder_destroy(&sb)
		return "", false
	}
	return strings.to_string(sb), true
}

@(private)
Redact_Byte_Span :: struct {
	lo, hi: u64,
}

@(private)
Redact_Spans :: struct {
	active:       bool,
	suppress_all: bool,
	spans:        [dynamic]Redact_Byte_Span,
}

@(private, optimization_mode = "favor_size")
redact_spans_destroy :: proc(rs: ^Redact_Spans) {
	if rs == nil { return }
	delete(rs.spans)
	rs^ = {}
}

// Walks `doc` iteratively, matching RFC 6901 JSON Pointers against `redact_paths`.
// When `rs != nil`, records byte spans of redacted subtrees; when `tt != nil`, emits a
// redacted token stream replacing matched subtrees with `model.DEFAULT_REDACT_MASK`.
@(private = "file", optimization_mode = "favor_size")
walk_redact_doc :: proc(
	doc: ^tape.Document,
	redact_paths: []string,
	rs: ^Redact_Spans,
	tt: ^engine.Write_Token_Tape,
	alloc: runtime.Allocator,
) -> bool {
	Walk_Frame :: struct {
		it:      tape.Children,
		is_obj:  bool,
		idx:     int,
		ptr_len: int,
	}
	stack, serr := make([dynamic]Walk_Frame, 0, 8, alloc)
	if serr != nil { return false }
	defer {
		for &f in stack { tape.destroy_children(&f.it) }
		delete(stack)
	}
	ptr_sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&ptr_sb)
	r := tape.Reader{doc = doc}

	record_subtree_span :: proc(doc: ^tape.Document, node: tape.Node_Index, rs: ^Redact_Spans) -> bool {
		if int(node) < 0 || int(node) >= len(doc.nodes) { return true }
		root := doc.nodes[node]
		sub_end := node + tape.Node_Index(root.n) if root.kind >= .Array else node + 1
		if int(sub_end) > len(doc.nodes) { sub_end = tape.Node_Index(len(doc.nodes)) }
		lo, hi := max(u64), u64(0)
		has_span := false
		for ti := node; ti < sub_end; ti += 1 {
			tk := doc.nodes[ti]
			if tk.lo != tape.NO_BYTE {
				lo = min(lo, tk.lo)
				hi = max(hi, tk.lo + u64(tk.n) if tk.kind < .Array else tk.lo + 1)
				has_span = true
			}
			if doc.ext != nil {
				for fact in tape.facts_of(doc, ti) {
					if fact.kind != .Attribute { continue }
					_, val := tape.attribute(doc, fact)
					if val.lo != tape.NO_BYTE {
						lo = min(lo, val.lo)
						hi = max(hi, val.lo + u64(val.n))
						has_span = true
					}
				}
			}
		}
		if doc.format != nil && doc.format.close_end != nil && root.kind >= .Array {
			if ce, ok := doc.format.close_end(doc, node); ok && ce != tape.NO_BYTE {
				hi = max(hi, ce)
			}
		}
		if !has_span { return true }
		_, aerr := append(&rs.spans, Redact_Byte_Span{lo = lo, hi = hi})
		return aerr == nil
	}

	visit :: proc(
		doc: ^tape.Document,
		r: tape.Reader,
		node: tape.Node_Index,
		saved_len: int,
		ptr_sb: ^strings.Builder,
		redact_paths: []string,
		rs: ^Redact_Spans,
		tt: ^engine.Write_Token_Tape,
		stack: ^[dynamic]Walk_Frame,
		alloc: runtime.Allocator,
	) -> bool {
		if model.redact_pointer_matches(strings.to_string(ptr_sb^), redact_paths) {
			resize(&ptr_sb.buf, saved_len)
			if rs != nil { return record_subtree_span(doc, node, rs) }
			return engine.token_tape_take(tt, .String, model.DEFAULT_REDACT_MASK) == nil
		}
		nk := doc.nodes[node].kind
		if nk == .Object || nk == .Array {
			is_obj := nk == .Object
			if tt != nil && !tt_open(tt, .Object if is_obj else .Array) { return false }
			it, _, cerr := tape.children(r, node, alloc, .Group)
			if cerr != nil { return false }
			if _, aerr := append(stack, Walk_Frame{it = it, is_obj = is_obj, ptr_len = saved_len}); aerr != nil {
				tape.destroy_children(&it)
				return false
			}
			return true
		}
		resize(&ptr_sb.buf, saved_len)
		if tt != nil {
			return engine.tokens_of(doc, node, tt, engine.token_tape_take, alloc) == nil
		}
		return true
	}

	if !visit(doc, r, tape.ROOT, 0, &ptr_sb, redact_paths, rs, tt, &stack, alloc) {
		return false
	}
	num_buf: [24]u8
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		ck, cv, p := tape.next_child(r, &f.it, .Group)
		if p != .Found {
			if tt != nil && !tt_close(tt) { return false }
			restore := f.ptr_len
			tape.destroy_children(&f.it)
			pop(&stack)
			resize(&ptr_sb.buf, restore)
			continue
		}
		saved_len := strings.builder_len(ptr_sb)
		if f.is_obj {
			tok: tape.Token
			if ck != tape.NO_NODE {
				tok = doc.nodes[ck]
			} else if f.it.keys_n != 0 {
				tok = tape.cell_key(r, f.it)
			} else {
				return false
			}
			stack_k: [128]u8
			ks, kowned, kst := tape.decode_text(doc, tok, stack_k[:], alloc)
			defer if kowned != nil { delete(kowned, alloc) }
			if kst != .Ok || (tt != nil && engine.token_tape_take(tt, .Key, ks) != nil) || tape.append_pointer_seg(&ptr_sb.buf, ks) != nil {
				return false
			}
		} else {
			if _, werr := strings.write_string(&ptr_sb, fmt.bprintf(num_buf[:], "/%d", f.idx)); werr != nil {
				return false
			}
		}
		f.idx += 1
		if !visit(doc, r, cv, saved_len, &ptr_sb, redact_paths, rs, tt, &stack, alloc) {
			return false
		}
	}
	return true
}

@(private, optimization_mode = "favor_size")
redact_spans_collect :: proc(
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	redact_paths: []string,
	alloc: runtime.Allocator,
) -> (rs: Redact_Spans) {
	if len(redact_paths) == 0 { return {} }
	rs.active = true
	rs.spans.allocator = alloc

	build_ro := ro
	build_ro.dups = .All
	doc, berr := engine.build(src, sp, build_ro, alloc)
	if berr != nil {
		if _, is_bo := berr.(tape.Bad_Option); is_bo {
			doc, berr = engine.build(src, sp, ro, alloc)
		}
		if berr != nil {
			rs.suppress_all = true
			return rs
		}
	}
	defer tape.destroy_document(&doc)
	if len(doc.nodes) == 0 { return rs }
	if !walk_redact_doc(&doc, redact_paths, &rs, nil, alloc) {
		rs.suppress_all = true
	}
	return rs
}

@(private, optimization_mode = "favor_size")
snippet_overlaps_redacted :: proc "contextless" (rs: ^Redact_Spans, psrc: []u8, place_off, off: u64) -> bool {
	if rs == nil || !rs.active { return false }
	if rs.suppress_all { return true }
	if len(rs.spans) == 0 || len(psrc) == 0 { return false }

	pos := int(min(off, u64(len(psrc))))
	if pos == len(psrc) && pos > 0 && psrc[pos - 1] == '\n' {
		pos -= 1
		if pos > 0 && psrc[pos - 1] == '\r' { pos -= 1 }
	}
	line_lo := pos
	for line_lo > 0 && psrc[line_lo - 1] != '\n' { line_lo -= 1 }
	line_hi := pos
	for line_hi < len(psrc) && psrc[line_hi] != '\n' { line_hi += 1 }
	llo, lhi := u64(line_lo), u64(line_hi)
	for sp in rs.spans {
		if place_off + sp.lo <= lhi && place_off + sp.hi >= llo {
			return true
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
redact_record_bytes :: proc(src: []u8, sp: engine.Spec, ro: tape.Options, redact_paths: []string, alloc: runtime.Allocator) -> (out: []u8, owned: bool, ok: bool) {
	if len(redact_paths) == 0 { return src, false, true }
	doc, berr := engine.build(src, sp, ro, alloc)
	if berr != nil { return nil, false, false }
	defer tape.destroy_document(&doc)
	if len(doc.nodes) == 0 { return nil, false, false }

	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return nil, false, false }
	defer engine.token_tape_drop(&tt)
	if !walk_redact_doc(&doc, redact_paths, nil, &tt, alloc) { return nil, false, false }

	rdoc, derr := engine.token_tape_document(&tt)
	if derr != nil { return nil, false, false }
	e, ok_e := engine.entry_of_spec(sp)
	out_sp := sp if (ok_e && !e.binary && !e.tabular) else engine.spec_of_id(.Json)
	txt, _, werr := engine.write(&rdoc, out_sp, {}, alloc)
	if werr != nil && out_sp != engine.spec_of_id(.Json) {
		delete(txt, alloc)
		txt, _, werr = engine.write(&rdoc, engine.spec_of_id(.Json), {}, alloc)
	}
	if werr != nil {
		delete(txt, alloc)
		return nil, false, false
	}
	return txt, true, true
}

@(private, optimization_mode = "favor_size")
quarantine_write_invalid :: proc(
	qw: ^Quarantine_Writer,
	rec_no: i64,
	display: string,
	entries: []engine.Check_Error,
	src: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	redact_paths: []string = nil,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	lidx: ^tape.Line_Index = nil,
) -> bool {
	Invalid_Ctx :: struct { entries: []engine.Check_Error, redact_paths: []string }
	ictx := Invalid_Ctx{entries = entries, redact_paths = redact_paths}
	first_at := entries[0].at if (len(entries) > 0 && entries[0].at != tape.NO_BYTE) else tape.NO_BYTE
	return quarantine_emit(qw, rec_no, display, first_at, src, sp, ro, place_src, place_off, redact_paths, line_offset, col_offset, lidx, &ictx, proc(tt: ^engine.Write_Token_Tape, raw: rawptr, alloc: runtime.Allocator) -> bool {
		c := (^Invalid_Ctx)(raw)
		for ce in c.entries {
			mk := model.map_rules_kind(ce.kind)
			ptr, ptr_owned, ptr_ok := schema_problem_pointer(ce, mk, alloc)
			if !ptr_ok { return false }
			msg, mok := schema_error_msg_for(ce, mk, ptr, c.redact_paths, alloc)
			ok := mok && quarantine_err_obj(tt, ptr, model.error_code(mk), msg, alloc)
			if mok { delete(msg, alloc) }
			if ptr_owned { delete(ptr, alloc) }
			if !ok { return false }
		}
		return true
	}, alloc)
}

@(private, optimization_mode = "favor_size")
quarantine_write_sq_invalid :: proc(
	qw: ^Quarantine_Writer, rec_no: i64, display: string,
	findings: []stury.Sq_Check_Finding, runtime_msg: string,
	src: []u8, sp: engine.Spec, ro: tape.Options, alloc: runtime.Allocator,
	place_src: []u8 = nil, place_off: u64 = 0, redact_paths: []string = nil,
	line_offset: i64 = 0, col_offset: i64 = 0, lidx: ^tape.Line_Index = nil,
) -> bool {
	Sq_Ctx :: struct { findings: []stury.Sq_Check_Finding, runtime_msg: string }
	sctx := Sq_Ctx{findings = findings, runtime_msg = runtime_msg}
	first_at := u64(findings[0].offset) if (len(findings) > 0 && findings[0].has_loc && findings[0].offset >= 0) else tape.NO_BYTE
	return quarantine_emit(qw, rec_no, display, first_at, src, sp, ro, place_src, place_off, redact_paths, line_offset, col_offset, lidx, &sctx, proc(tt: ^engine.Write_Token_Tape, raw: rawptr, alloc: runtime.Allocator) -> bool {
		c := (^Sq_Ctx)(raw)
		for f in c.findings {
			if !quarantine_err_obj(tt, f.path, "sq.check" if f.severity == .Error else "sq.warning", f.message, alloc) { return false }
		}
		if len(c.findings) == 0 && c.runtime_msg != "" {
			return quarantine_err_obj(tt, "", "sq.runtime", c.runtime_msg, alloc)
		}
		return true
	}, alloc)
}

@(private, optimization_mode = "favor_size")
print_bad_records_skipped :: proc(osink: ^Out_Stream, stderr_w: io.Writer, count: u64, disp := "") {
	if count == 0 || stderr_w.procedure == nil { return }
	if osink != nil { _ = out_stream_flush(osink) }
	s := "" if count == 1 else "s"
	if disp != "" {
		fmt.wprintf(stderr_w, "stury: %s: %d bad record%s skipped\n", disp, count, s)
	} else {
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", count, s)
	}
}
