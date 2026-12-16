package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

// `--quarantine` JSONL writer.

@(private)
Quarantine_Writer :: struct {
	file:         ^os.File,
	close_file:   bool,
	active:       bool,
	write_failed: bool,
	redact:       bool,
	path:         string,
	alloc:        runtime.Allocator,
}

@(private = "file")
REDACTED_RECORD_FALLBACK :: "[REDACTED: unable to redact record]"

@(private)
MAX_QUARANTINE_TEXT_BYTES :: 64 * 1024

@(private, optimization_mode = "favor_size")
quarantine_open :: proc(qw: ^Quarantine_Writer, path: string, stderr_w: io.Writer, alloc: runtime.Allocator, redact := false) -> bool {
	if path == "/dev/stdout" || path == "/dev/stderr" {
		qw^ = {file = os.stdout if path == "/dev/stdout" else os.stderr, active = true, redact = redact, path = path, alloc = alloc}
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
	qw^ = {file = f, close_file = true, active = true, redact = redact, path = path, alloc = alloc}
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
		if qw.file != nil {
			if cerr := os.close(qw.file); cerr != nil && !qw.write_failed {
				qw.write_failed = true
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error: Could not write file %s: %s\n", qw.path, os.error_string(cerr))
				}
			}
		}
	}
	qw.active, qw.file, qw.close_file = false, nil, false
}

@(private, optimization_mode = "favor_size")
tt_kv :: proc(tt: ^engine.Write_Token_Tape, k: string, kind: engine.Write_Token_Kind, v: string) -> bool {
	return engine.token_tape_take(tt, .Key, k) == nil && engine.token_tape_take(tt, kind, v) == nil
}

@(private, optimization_mode = "favor_size")
tt_open :: proc(tt: ^engine.Write_Token_Tape, kind: engine.Write_Token_Kind) -> bool {
	return engine.token_tape_take(tt, kind, "") == nil
}

@(private, optimization_mode = "favor_size")
tt_key_open :: proc(tt: ^engine.Write_Token_Tape, k: string, kind: engine.Write_Token_Kind) -> bool {
	return engine.token_tape_take(tt, .Key, k) == nil && engine.token_tape_take(tt, kind, "") == nil
}

@(private, optimization_mode = "favor_size")
tt_close :: proc(tt: ^engine.Write_Token_Tape) -> bool {
	return engine.token_tape_take(tt, .Close, "") == nil
}

@(private, optimization_mode = "favor_size")
tt_kv_safe :: proc(tt: ^engine.Write_Token_Tape, k, v: string, alloc: runtime.Allocator) -> bool {
	s, owned := sanitize_utf8_text(transmute([]u8)v, alloc)
	defer if owned { delete(s, alloc) }
	return tt_kv(tt, k, .String, s)
}

@(private, optimization_mode = "favor_size")
tt_kv_int :: proc(tt: ^engine.Write_Token_Tape, k: string, v: int) -> bool {
	num_buf: [24]u8
	return tt_kv(tt, k, .Number, strconv.write_int(num_buf[:], i64(v), 10))
}

@(private, optimization_mode = "favor_size")
tt_finish_json :: proc(tt: ^engine.Write_Token_Tape, osink: ^Out_Stream, indent: u8, alloc: runtime.Allocator) -> bool {
	doc, derr := engine.token_tape_document(tt)
	if derr != nil { return false }
	return write_doc_line(osink, &doc, engine.spec_of_id(.Json), {indent = indent}, alloc)
}

@(private, optimization_mode = "favor_size")
resolve_schema_error_msg :: proc(
	e: model.Error_Entry,
	entries: []engine.Check_Error,
	idx: int,
	redact_paths: []string,
	alloc: runtime.Allocator,
) -> string {
	popts := model.Problem_Opts{redact_paths = redact_paths}
	msg: string
	if len(redact_paths) > 0 && pointer_matches_redact(e.pointer, redact_paths) {
		msg, _ = model.entry_message(e, alloc, popts)
	} else if idx < len(entries) {
		msg, _ = schema.error_message(entries[idx], alloc)
	} else {
		msg, _ = model.entry_message(e, alloc, popts)
	}
	return msg
}

@(private, optimization_mode = "favor_size")
sanitize_utf8_text :: proc(text: []u8, alloc: runtime.Allocator) -> (s: string, owned: bool) {
	raw := string(text)
	if utf8.valid_string(raw) {
		return raw, false
	}
	sb := strings.builder_make(0, len(text) + 16, alloc)
	i := 0
	for i < len(text) {
		r, n := utf8.decode_rune(text[i:])
		if r == utf8.RUNE_ERROR && n == 1 {
			strings.write_rune(&sb, utf8.RUNE_ERROR)
			i += 1
		} else {
			strings.write_bytes(&sb, text[i:i + n])
			i += n
		}
	}
	return strings.to_string(sb), true
}

@(private = "file", optimization_mode = "favor_size")
quarantine_begin_entry :: proc(tt: ^engine.Write_Token_Tape, rec_no: i64, at_str: string, text: []u8, alloc: runtime.Allocator) -> bool {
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
	num_buf: [24]u8
	ok := engine.token_tape_take(tt, .Object, "") == nil &&
		tt_kv(tt, "record", .Number, fmt.bprintf(num_buf[:], "%d", rec_no)) &&
		tt_kv(tt, "at", .String, at_str) &&
		tt_kv(tt, "text", .String, safe_text)
	if ok && truncated {
		ok = tt_kv(tt, "truncated", .True, "")
	}
	return ok && engine.token_tape_take(tt, .Key, "problem") == nil
}

@(private = "file", optimization_mode = "favor_size")
quarantine_emit_doc :: proc(qw: ^Quarantine_Writer, tt: ^engine.Write_Token_Tape, alloc: runtime.Allocator) -> bool {
	if engine.token_tape_take(tt, .Close, "") != nil {
		qw.write_failed = true
		return false
	}
	doc, derr := engine.token_tape_document(tt)
	if derr != nil {
		qw.write_failed = true
		return false
	}
	txt, _, werr := engine.write(&doc, engine.spec_of_id(.Json), {}, alloc)
	if werr != nil {
		qw.write_failed = true
		return false
	}
	defer delete(txt, alloc)
	line, aerr := make([]u8, len(txt) + 1, alloc)
	if aerr != nil {
		qw.write_failed = true
		return false
	}
	defer delete(line, alloc)
	copy(line, txt)
	line[len(txt)] = '\n'
	if write_all_os_file(qw.file, line) != nil {
		qw.write_failed = true
		return false
	}
	return true
}

// Reports whether in-band structured error envelopes (`--stream-errors` without jq `--stream`)
// should be interleaved on stdout for record-level parse/budget errors.
@(private)
inband_stream_errors :: #force_inline proc "contextless" (o: ^Options) -> bool {
	return o != nil && o.stream_errors && !o.stream
}

// Formats a structured bad-record envelope (`{"record":N,"at":...,"text":...,"problem":...}\n`)
// into an owned `[]u8` slice, shared by `--quarantine` (sidecar file) and `--stream-errors` (stdout).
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
	msg := exceeded_message(ex.kind) if is_ex else tape.error_message(err_buf[:], err, msg_src, e.format)
	at_str, at_owned := display, false
	err_at := tape.NO_BYTE
	if f, is_f := err.(tape.Fault); is_f {
		err_at = f.at
	} else if is_ex {
		err_at = ex.at
	}
	if err_at != tape.NO_BYTE && !e.binary {
		local_lidx: tape.Line_Index
		use_lidx := lidx
		if use_lidx == nil {
			local_lidx = tape.Line_Index{allocator = alloc}
			use_lidx = &local_lidx
		}
		defer if lidx == nil { tape.destroy_line_index(&local_lidx) }
		pl := tape.offset_place(psrc, use_lidx, min(place_off + err_at, u64(len(psrc))), 0, 1, alloc)
		col := i64(pl.col) + (col_offset if pl.line == 1 else 0)
		at_str, at_owned = fmt.aprintf("%s:%d:%d", display, i64(pl.line) + line_offset, col, allocator = alloc), true
	}
	defer if at_owned { delete(at_str, alloc) }

	tt: engine.Write_Token_Tape
	emit_raw := transmute([]u8)string(REDACTED_RECORD_FALLBACK) if redact else text
	if !quarantine_begin_entry(&tt, rec_no, at_str, emit_raw, alloc) {
		engine.token_tape_drop(&tt)
		return nil, false
	}
	defer engine.token_tape_drop(&tt)
	title := "Budget exceeded" if is_ex else "Bad record"
	code := "budget" if is_ex else "walk"
	tok_ok := engine.token_tape_take(&tt, .Object, "") == nil &&
		tt_kv(&tt, "title", .String, title) &&
		tt_kv(&tt, "status", .Number, "400") &&
		engine.token_tape_take(&tt, .Key, "errors") == nil &&
		engine.token_tape_take(&tt, .Array, "") == nil &&
		engine.token_tape_take(&tt, .Object, "") == nil &&
		tt_kv(&tt, "pointer", .String, "") &&
		tt_kv(&tt, "code", .String, code) &&
		tt_kv(&tt, "message", .String, msg if msg != "" else "parse error") &&
		engine.token_tape_take(&tt, .Close, "") == nil &&
		engine.token_tape_take(&tt, .Close, "") == nil &&
		engine.token_tape_take(&tt, .Close, "") == nil &&
		engine.token_tape_take(&tt, .Close, "") == nil
	if !tok_ok {
		return nil, false
	}
	doc, derr := engine.token_tape_document(&tt)
	if derr != nil {
		return nil, false
	}
	txt, _, werr := engine.write(&doc, engine.spec_of_id(.Json), {}, alloc)
	if werr != nil {
		return nil, false
	}
	defer delete(txt, alloc)
	out, aerr := make([]u8, len(txt) + 1, alloc)
	if aerr != nil {
		return nil, false
	}
	copy(out, txt)
	out[len(txt)] = '\n'
	return out, true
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
	if write_all_os_file(qw.file, line) != nil {
		qw.write_failed = true
		return false
	}
	return true
}

// Writes the structured bad-record envelope interleaved onto stdout (`osink`) for `--stream-errors`.
@(private, optimization_mode = "favor_size")
stream_error_write_bad :: proc(
	osink: ^Out_Stream,
	rec_no: i64,
	display: string,
	err: tape.Error,
	text: []u8,
	sp: engine.Spec,
	alloc: runtime.Allocator,
	redact := false,
	seq := false,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
	lidx: ^tape.Line_Index = nil,
) -> bool {
	if osink == nil { return false }
	line, ok := quarantine_format_bad_line(rec_no, display, err, text, sp, alloc, redact = redact, place_src = place_src, place_off = place_off, line_offset = line_offset, col_offset = col_offset, lidx = lidx)
	if !ok { return false }
	defer delete(line, alloc)
	if seq {
		rs := [1]u8{0x1e}
		if !out_stream_write(osink, rs[:]) { return false }
	}
	return out_stream_bytes(osink, line)
}

@(private = "file", optimization_mode = "favor_size")
append_json_pointer_token :: proc(base, token: string, alloc: runtime.Allocator) -> (string, bool) {
	sb := strings.builder_make(0, len(base) + len(token) + 4, alloc)
	if _, err := strings.write_string(&sb, base); err != nil || !append_pointer_seg(&sb, token) {
		strings.builder_destroy(&sb)
		return "", false
	}
	return strings.to_string(sb), true
}

@(private, optimization_mode = "favor_size")
make_problem_entries :: proc(entries: []engine.Check_Error, alloc: runtime.Allocator) -> ([]model.Error_Entry, []bool, bool) {
	me, aerr := make([]model.Error_Entry, len(entries), alloc)
	if aerr != nil {
		return nil, nil, false
	}
	owned_ptrs, perr := make([]bool, len(entries), alloc)
	if perr != nil {
		delete(me, alloc)
		return nil, nil, false
	}
	for ce, i in entries {
		mk := model.map_rules_kind(ce.kind)
		ptr := ce.instance_location
		if mk == .Missing_Field && ce.expected != "" {
			if joined, jok := append_json_pointer_token(ce.instance_location, ce.expected, alloc); jok {
				ptr = joined
				owned_ptrs[i] = true
			}
		}
		entry := model.Error_Entry{kind = mk, at = ce.at, pointer = ptr}
		if mk == .Wrong_Kind && ce.expected != "" {
			cloned, cerr := strings.clone(ce.expected, alloc)
			if cerr != nil {
				free_problem_entries(me[:i], owned_ptrs[:i], alloc)
				delete(me, alloc)
				delete(owned_ptrs, alloc)
				return nil, nil, false
			}
			entry.want = {text = cloned}
		} else if mk == .Missing_Field && ce.expected != "" {
			entry.operand = fmt.aprintf("member %q", ce.expected, allocator = alloc)
		} else {
			entry.operand, _ = schema.error_message(ce, alloc)
		}
		me[i] = entry
	}
	return me, owned_ptrs, true
}

@(private, optimization_mode = "favor_size")
free_problem_entries :: proc(me: []model.Error_Entry, owned_ptrs: []bool, alloc: runtime.Allocator) {
	for item, i in me {
		if i < len(owned_ptrs) && owned_ptrs[i] && item.pointer != "" { delete(item.pointer, alloc) }
		if item.want.text != "" { delete(item.want.text, alloc) }
		if item.operand != "" { delete(item.operand, alloc) }
	}
	delete(me, alloc)
	delete(owned_ptrs, alloc)
}

@(private, optimization_mode = "favor_size")
pointer_matches_redact :: proc(pointer: string, patterns: []string) -> bool {
	for pat in patterns {
		if len(pat) == 0 { return true }
		if pat[0] != '/' { continue }
		if len(pointer) == 0 || pointer[0] != '/' { continue }
		prest := pat[1:]
		irest := pointer[1:]
		ok := true
		for {
			pslash := strings.index_byte(prest, '/')
			pseg := prest[:pslash] if pslash >= 0 else prest
			islash := strings.index_byte(irest, '/')
			iseg := irest[:islash] if islash >= 0 else irest
			if pseg != "*" && pseg != iseg {
				ok = false
				break
			}
			if pslash < 0 { break }
			if islash < 0 { ok = false; break }
			prest = prest[pslash + 1:]
			irest = irest[islash + 1:]
		}
		if ok { return true }
	}
	return false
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

	Span_Frame :: struct {
		it:      tape.Children,
		is_obj:  bool,
		idx:     int,
		ptr_len: int,
	}
	stack := make([dynamic]Span_Frame, 0, 8, alloc)
	defer {
		for &f in stack { tape.destroy_children(&f.it) }
		delete(stack)
	}
	ptr_sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&ptr_sb)
	r := tape.Reader{doc = &doc}

	record_subtree_span :: proc(doc: ^tape.Document, node: tape.Node_Index, rs: ^Redact_Spans) -> bool {
		if int(node) < 0 || int(node) >= len(doc.nodes) { return true }
		root := doc.nodes[node]
		sub_end := node + tape.Node_Index(root.n) if root.kind >= .Array else node + 1
		if int(sub_end) > len(doc.nodes) { sub_end = tape.Node_Index(len(doc.nodes)) }
		lo := max(u64)
		hi := u64(0)
		has_span := false
		for ti := node; ti < sub_end; ti += 1 {
			tk := doc.nodes[ti]
			if tk.lo != tape.NO_BYTE {
				lo = min(lo, tk.lo)
				tk_hi := tk.lo + u64(tk.n) if tk.kind < .Array else tk.lo + 1
				hi = max(hi, tk_hi)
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
		if hi < lo { hi = lo }
		_, aerr := append(&rs.spans, Redact_Byte_Span{lo = lo, hi = hi})
		return aerr == nil
	}

	visit_node :: proc(
		doc: ^tape.Document,
		r: tape.Reader,
		node: tape.Node_Index,
		saved_len: int,
		ptr_sb: ^strings.Builder,
		redact_paths: []string,
		rs: ^Redact_Spans,
		stack: ^[dynamic]Span_Frame,
		alloc: runtime.Allocator,
	) -> bool {
		if pointer_matches_redact(strings.to_string(ptr_sb^), redact_paths) {
			resize(&ptr_sb.buf, saved_len)
			return record_subtree_span(doc, node, rs)
		}
		nk := doc.nodes[node].kind
		if nk == .Object || nk == .Array {
			it, _, cerr := tape.children(r, node, alloc, .Group)
			if cerr != nil { return false }
			if _, aerr := append(stack, Span_Frame{it = it, is_obj = nk == .Object, ptr_len = saved_len}); aerr != nil {
				tape.destroy_children(&it)
				return false
			}
			return true
		}
		resize(&ptr_sb.buf, saved_len)
		return true
	}

	if !visit_node(&doc, r, tape.ROOT, 0, &ptr_sb, redact_paths, &rs, &stack, alloc) {
		rs.suppress_all = true
		return rs
	}
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		ck, cv, p := tape.next_child(r, &f.it, .Group)
		if p != .Found {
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
				rs.suppress_all = true
				return rs
			}
			stack_k: [128]u8
			ks, kowned, kst := tape.decode_text(&doc, tok, stack_k[:], alloc)
			defer if kowned != nil { delete(kowned, alloc) }
			if kst != .Ok || !append_pointer_seg(&ptr_sb, ks) {
				rs.suppress_all = true
				return rs
			}
		} else {
			fmt.sbprintf(&ptr_sb, "/%d", f.idx)
		}
		f.idx += 1
		if !visit_node(&doc, r, cv, saved_len, &ptr_sb, redact_paths, &rs, &stack, alloc) {
			rs.suppress_all = true
			return rs
		}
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
	llo := u64(line_lo)
	lhi := u64(line_hi)
	for sp in rs.spans {
		slo := place_off + sp.lo
		shi := place_off + sp.hi
		if slo <= lhi && shi >= llo {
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

	Redact_Frame :: struct {
		it:      tape.Children,
		is_obj:  bool,
		idx:     int,
		ptr_len: int,
	}
	stack := make([dynamic]Redact_Frame, 0, 8, alloc)
	defer {
		for &f in stack { tape.destroy_children(&f.it) }
		delete(stack)
	}
	ptr_sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&ptr_sb)
	r := tape.Reader{doc = &doc}

	emit_node :: proc(
		doc: ^tape.Document,
		r: tape.Reader,
		node: tape.Node_Index,
		saved_len: int,
		ptr_sb: ^strings.Builder,
		redact_paths: []string,
		tt: ^engine.Write_Token_Tape,
		stack: ^[dynamic]Redact_Frame,
		alloc: runtime.Allocator,
	) -> bool {
		if pointer_matches_redact(strings.to_string(ptr_sb^), redact_paths) {
			resize(&ptr_sb.buf, saved_len)
			return engine.token_tape_take(tt, .String, model.DEFAULT_REDACT_MASK) == nil
		}
		nk := doc.nodes[node].kind
		if nk == .Object || nk == .Array {
			is_obj := nk == .Object
			if engine.token_tape_take(tt, .Object if is_obj else .Array, "") != nil { return false }
			it, _, cerr := tape.children(r, node, alloc, .Group)
			if cerr != nil { return false }
			append(stack, Redact_Frame{it = it, is_obj = is_obj, ptr_len = saved_len})
			return true
		}
		resize(&ptr_sb.buf, saved_len)
		return engine.tokens_of(doc, node, tt, engine.token_tape_take, alloc) == nil
	}

	if !emit_node(&doc, r, tape.ROOT, 0, &ptr_sb, redact_paths, &tt, &stack, alloc) {
		return nil, false, false
	}
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		ck, cv, p := tape.next_child(r, &f.it, .Group)
		if p != .Found {
			if engine.token_tape_take(&tt, .Close, "") != nil { return nil, false, false }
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
				return nil, false, false
			}
			stack_k: [128]u8
			ks, kowned, kst := tape.decode_text(&doc, tok, stack_k[:], alloc)
			defer if kowned != nil { delete(kowned, alloc) }
			if kst != .Ok || engine.token_tape_take(&tt, .Key, ks) != nil || !append_pointer_seg(&ptr_sb, ks) {
				return nil, false, false
			}
		} else {
			fmt.sbprintf(&ptr_sb, "/%d", f.idx)
		}
		f.idx += 1
		if !emit_node(&doc, r, cv, saved_len, &ptr_sb, redact_paths, &tt, &stack, alloc) {
			return nil, false, false
		}
	}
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
	if qw == nil || !qw.active || qw.write_failed { return false }
	psrc := place_src if len(place_src) > 0 else src
	e, _ := engine.entry_of_spec(sp)
	at_str: string
	if e.binary {
		off := place_off + (entries[0].at if len(entries) > 0 else 0)
		at_str = fmt.aprintf("%s:byte %d", display, off, allocator = alloc)
	} else {
		local_lidx: tape.Line_Index
		use_lidx := lidx
		if use_lidx == nil {
			local_lidx = tape.Line_Index{allocator = alloc}
			use_lidx = &local_lidx
		}
		defer if lidx == nil { tape.destroy_line_index(&local_lidx) }
		if len(entries) > 0 {
			pl := tape.offset_place(psrc, use_lidx, min(place_off + entries[0].at, u64(len(psrc))), 0, 1, alloc)
			at_str = fmt.aprintf("%s:%d:%d", display, pl.line + u64(line_offset), pl.col + (u64(col_offset) if pl.line == 1 else 0), allocator = alloc)
		} else {
			at_str = fmt.aprintf("%s:%d:%d", display, 1 + line_offset, 1 + col_offset, allocator = alloc)
		}
	}
	defer delete(at_str, alloc)

	me, owned_ptrs, me_ok := make_problem_entries(entries, alloc)
	if !me_ok {
		qw.write_failed = true
		return false
	}
	defer free_problem_entries(me, owned_ptrs, alloc)

	rec_text, rec_owned, rec_ok := redact_record_bytes(src, sp, ro, redact_paths, alloc)
	defer if rec_owned { delete(rec_text, alloc) }
	if !rec_ok {
		rec_text = transmute([]u8)string(REDACTED_RECORD_FALLBACK)
	}

	tt: engine.Write_Token_Tape
	if !quarantine_begin_entry(&tt, rec_no, at_str, rec_text, alloc) {
		engine.token_tape_drop(&tt)
		qw.write_failed = true
		return false
	}
	defer engine.token_tape_drop(&tt)
	ok := engine.token_tape_take(&tt, .Object, "") == nil &&
		tt_kv(&tt, "title", .String, "Invalid input") &&
		tt_kv(&tt, "status", .Number, "422") &&
		engine.token_tape_take(&tt, .Key, "errors") == nil &&
		engine.token_tape_take(&tt, .Array, "") == nil
	for e, idx in me {
		if !ok { break }
		msg := resolve_schema_error_msg(e, entries, idx, redact_paths, alloc)
		ok = tt_open(&tt, .Object) &&
			tt_kv(&tt, "pointer", .String, e.pointer) &&
			tt_kv(&tt, "code", .String, model.error_code(e.kind)) &&
			tt_kv(&tt, "message", .String, msg) &&
			tt_close(&tt)
		delete(msg, alloc)
	}
	ok = ok &&
		engine.token_tape_take(&tt, .Close, "") == nil &&
		engine.token_tape_take(&tt, .Close, "") == nil
	if !ok {
		qw.write_failed = true
		return false
	}
	return quarantine_emit_doc(qw, &tt, alloc)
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
