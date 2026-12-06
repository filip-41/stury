package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/ddl"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"

// ---- `--quarantine` JSONL Writer ----

Quarantine_Writer :: struct {
	file:         ^os.File,
	close_file:   bool,
	active:       bool,
	write_failed: bool,
	path:         string,
	alloc:        runtime.Allocator,
}

quarantine_open :: proc(qw: ^Quarantine_Writer, path: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	if path == "/dev/stdout" || path == "/dev/stderr" {
		qw^ = {file = os.stdout if path == "/dev/stdout" else os.stderr, active = true, path = path, alloc = alloc}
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
	qw^ = {file = f, close_file = true, active = true, path = path, alloc = alloc}
	return true
}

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

@(private)
tt_kv :: proc(tt: ^engine.Write_Token_Tape, k: string, kind: engine.Write_Token_Kind, v: string) -> bool {
	return engine.token_tape_take(tt, .Key, k) == nil && engine.token_tape_take(tt, kind, v) == nil
}

@(private)
tt_open :: proc(tt: ^engine.Write_Token_Tape, kind: engine.Write_Token_Kind) -> bool {
	return engine.token_tape_take(tt, kind, "") == nil
}

@(private)
tt_key_open :: proc(tt: ^engine.Write_Token_Tape, k: string, kind: engine.Write_Token_Kind) -> bool {
	return engine.token_tape_take(tt, .Key, k) == nil && engine.token_tape_take(tt, kind, "") == nil
}

@(private)
tt_close :: proc(tt: ^engine.Write_Token_Tape) -> bool {
	return engine.token_tape_take(tt, .Close, "") == nil
}

@(private)
tt_kv_safe :: proc(tt: ^engine.Write_Token_Tape, k, v: string, alloc: runtime.Allocator) -> bool {
	s, owned := sanitize_utf8_text(transmute([]u8)v, alloc)
	defer if owned { delete(s, alloc) }
	return tt_kv(tt, k, .String, s)
}

@(private)
tt_kv_int :: proc(tt: ^engine.Write_Token_Tape, k: string, v: int) -> bool {
	num_buf: [24]u8
	return tt_kv(tt, k, .Number, strconv.write_int(num_buf[:], i64(v), 10))
}

@(private)
tt_finish_json :: proc(tt: ^engine.Write_Token_Tape, osink: ^Out_Stream, indent: u8, alloc: runtime.Allocator) -> bool {
	doc, derr := engine.token_tape_document(tt)
	if derr != nil { return false }
	return write_doc_line(osink, &doc, engine.spec_of_id(.Json), {indent = indent}, alloc)
}

@(private)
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

@(private)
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

@(private = "file")
quarantine_begin_entry :: proc(tt: ^engine.Write_Token_Tape, rec_no: i64, at_str: string, text: []u8, alloc: runtime.Allocator) -> bool {
	if engine.token_tape_start(tt, false, 0, alloc) != nil { return false }
	safe_text, safe_owned := sanitize_utf8_text(text, alloc)
	defer if safe_owned { delete(safe_text, alloc) }
	num_buf: [24]u8
	return engine.token_tape_take(tt, .Object, "") == nil &&
		tt_kv(tt, "record", .Number, fmt.bprintf(num_buf[:], "%d", rec_no)) &&
		tt_kv(tt, "at", .String, at_str) &&
		tt_kv(tt, "text", .String, safe_text) &&
		engine.token_tape_take(tt, .Key, "problem") == nil
}

@(private = "file")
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
	n, ferr := os.write(qw.file, line)
	if ferr != nil || n < len(line) {
		qw.write_failed = true
		return false
	}
	return true
}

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
) -> bool {
	if qw == nil || !qw.active || qw.write_failed { return false }
	e, _ := engine.entry_of_spec(sp)
	psrc := place_src if len(place_src) > 0 else text
	err_buf: [512]u8
	msg := tape.error_message(err_buf[:], err, psrc, e.format)
	at_str, at_owned := display, false
	if f, is_f := err.(tape.Fault); is_f && f.at != tape.NO_BYTE && !e.binary {
		lidx := tape.Line_Index{allocator = alloc}
		defer tape.destroy_line_index(&lidx)
		pl := tape.offset_place(psrc, &lidx, min(place_off + f.at, u64(len(psrc))), 0, 1, alloc)
		col := i64(pl.col) + (col_offset if pl.line == 1 else 0)
		at_str, at_owned = fmt.aprintf("%s:%d:%d", display, i64(pl.line) + line_offset, col, allocator = alloc), true
	}
	defer if at_owned { delete(at_str, alloc) }

	tt: engine.Write_Token_Tape
	if !quarantine_begin_entry(&tt, rec_no, at_str, text, alloc) {
		engine.token_tape_drop(&tt)
		qw.write_failed = true
		return false
	}
	defer engine.token_tape_drop(&tt)
	ok := engine.token_tape_take(&tt, .Object, "") == nil &&
		tt_kv(&tt, "title", .String, "Bad record") &&
		tt_kv(&tt, "status", .Number, "400") &&
		engine.token_tape_take(&tt, .Key, "errors") == nil &&
		engine.token_tape_take(&tt, .Array, "") == nil &&
		engine.token_tape_take(&tt, .Object, "") == nil &&
		tt_kv(&tt, "pointer", .String, "") &&
		tt_kv(&tt, "code", .String, "walk") &&
		tt_kv(&tt, "message", .String, msg if msg != "" else "parse error") &&
		engine.token_tape_take(&tt, .Close, "") == nil &&
		engine.token_tape_take(&tt, .Close, "") == nil &&
		engine.token_tape_take(&tt, .Close, "") == nil
	if !ok {
		qw.write_failed = true
		return false
	}
	return quarantine_emit_doc(qw, &tt, alloc)
}

@(private = "file")
append_json_pointer_token :: proc(base, token: string, alloc: runtime.Allocator) -> (string, bool) {
	sb := strings.builder_make(0, len(base) + len(token) + 4, alloc)
	if _, err := strings.write_string(&sb, base); err != nil || !append_pointer_seg(&sb, token) {
		strings.builder_destroy(&sb)
		return "", false
	}
	return strings.to_string(sb), true
}

@(private)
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
		mk := model.Error_Kind(int(ce.kind)) if int(ce.kind) <= int(model.Error_Kind.Duplicate_Key) else .Check_Failed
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

@(private)
free_problem_entries :: proc(me: []model.Error_Entry, owned_ptrs: []bool, alloc: runtime.Allocator) {
	for item, i in me {
		if i < len(owned_ptrs) && owned_ptrs[i] && item.pointer != "" { delete(item.pointer, alloc) }
		if item.want.text != "" { delete(item.want.text, alloc) }
		if item.operand != "" { delete(item.operand, alloc) }
	}
	delete(me, alloc)
	delete(owned_ptrs, alloc)
}

@(private)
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

@(private = "file")
redact_record_bytes :: proc(src: []u8, sp: engine.Spec, ro: tape.Options, redact_paths: []string, alloc: runtime.Allocator) -> (out: []u8, owned: bool) {
	if len(redact_paths) == 0 { return src, false }
	doc, berr := engine.build(src, sp, ro, alloc)
	if berr != nil { return src, false }
	defer tape.destroy_document(&doc)
	if len(doc.nodes) == 0 { return src, false }

	tt: engine.Write_Token_Tape
	if engine.token_tape_start(&tt, false, 0, alloc) != nil { return src, false }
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
			it, _, cerr := tape.children(r, node, alloc)
			if cerr != nil { return false }
			append(stack, Redact_Frame{it = it, is_obj = is_obj, ptr_len = saved_len})
			return true
		}
		resize(&ptr_sb.buf, saved_len)
		return engine.tokens_of(doc, node, tt, engine.token_tape_take, alloc) == nil
	}

	if !emit_node(&doc, r, tape.ROOT, 0, &ptr_sb, redact_paths, &tt, &stack, alloc) {
		return src, false
	}
	for len(stack) > 0 {
		f := &stack[len(stack) - 1]
		ck, cv, p := tape.next_child(r, &f.it, .All)
		if p != .Found {
			if engine.token_tape_take(&tt, .Close, "") != nil { return src, false }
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
				return src, false
			}
			stack_k: [128]u8
			ks, kowned, kst := tape.decode_text(&doc, tok, stack_k[:], alloc)
			defer if kowned != nil { delete(kowned, alloc) }
			if kst != .Ok || engine.token_tape_take(&tt, .Key, ks) != nil || !append_pointer_seg(&ptr_sb, ks) {
				return src, false
			}
		} else {
			fmt.sbprintf(&ptr_sb, "/%d", f.idx)
		}
		f.idx += 1
		if !emit_node(&doc, r, cv, saved_len, &ptr_sb, redact_paths, &tt, &stack, alloc) {
			return src, false
		}
	}
	rdoc, derr := engine.token_tape_document(&tt)
	if derr != nil { return src, false }
	e, ok_e := engine.entry_of_spec(sp)
	out_sp := sp if (ok_e && !e.binary && !e.tabular) else engine.spec_of_id(.Json)
	txt, _, werr := engine.write(&rdoc, out_sp, {}, alloc)
	if werr != nil && out_sp != engine.spec_of_id(.Json) {
		delete(txt, alloc)
		txt, _, werr = engine.write(&rdoc, engine.spec_of_id(.Json), {}, alloc)
	}
	if werr != nil {
		delete(txt, alloc)
		return src, false
	}
	return txt, true
}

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
) -> bool {
	if qw == nil || !qw.active || qw.write_failed { return false }
	psrc := place_src if len(place_src) > 0 else src
	lidx := tape.Line_Index{allocator = alloc}
	defer tape.destroy_line_index(&lidx)
	at_str: string
	if len(entries) > 0 {
		pl := tape.offset_place(psrc, &lidx, min(place_off + entries[0].at, u64(len(psrc))), 0, 1, alloc)
		at_str = fmt.aprintf("%s:%d:%d", display, pl.line, pl.col, allocator = alloc)
	} else {
		at_str = fmt.aprintf("%s:1:1", display, allocator = alloc)
	}
	defer delete(at_str, alloc)

	me, owned_ptrs, me_ok := make_problem_entries(entries, alloc)
	if !me_ok {
		qw.write_failed = true
		return false
	}
	defer free_problem_entries(me, owned_ptrs, alloc)

	rec_text, rec_owned := redact_record_bytes(src, sp, ro, redact_paths, alloc)
	defer if rec_owned { delete(rec_text, alloc) }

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

// ---- Schema Compilation & Path-Contained Ref Loader ----

@(private)
Ref_Ctx :: struct {
	dir:             string,
	default_id:      engine.Format_Id,
	dups:            tape.Duplicates,
	budget:          tape.Budget,
	yaml_schema:     tape.Yaml_Dialect,
	yaml_schema_set: bool,
	alloc:           runtime.Allocator,
}

@(private)
path_to_file_uri :: proc(ap: string, alloc: runtime.Allocator) -> string {
	norm, was_alloc := strings.replace_all(ap, "\\", "/", alloc)
	defer if was_alloc { delete(norm, alloc) }
	if len(norm) > 0 && norm[0] == '/' {
		return strings.concatenate({"file://", norm}, alloc)
	}
	return strings.concatenate({"file:///", norm}, alloc)
}

@(private)
file_uri_to_path :: proc(uri: string) -> string {
	path := uri[len("file://"):] if strings.has_prefix(uri, "file://") else uri
	when ODIN_OS == .Windows {
		if len(path) >= 3 && path[0] == '/' && path[2] == ':' {
			return path[1:]
		}
	}
	return path
}

@(private)
canonical_path_of :: proc(path: string, alloc: runtime.Allocator) -> (real: string, ok: bool) {
	// Opening and fstat'ing resolves symlinks on macOS (`F_GETPATH`), Linux (`/proc/self/fd`),
	// and Windows (`GetFinalPathNameByHandleW`), avoiding `os.get_absolute_path`'s lexical-only
	// behavior on Windows.
	if f, ferr := os.open(path, os.O_RDONLY); ferr == nil {
		defer os.close(f)
		if fi, serr := os.fstat(f, alloc); serr == nil {
			if fi.fullpath != "" {
				return fi.fullpath, true
			}
			os.file_info_delete(fi, alloc)
		}
	}
	when ODIN_OS != .Windows {
		// Fallback for e.g. execute-only Unix directories where `open(O_RDONLY)` fails with EACCES:
		// `os.get_absolute_path` uses `posix.realpath` on macOS/BSD and `open`+`/proc/self/fd` on Linux.
		if ap, aerr := os.get_absolute_path(path, alloc); aerr == nil && ap != "" {
			return ap, true
		}
	}
	return "", false
}

@(private = "file")
path_is_within :: proc(base_raw, target_raw: string) -> bool {
	base := strings.trim_right(base_raw, "/\\")
	target := strings.trim_right(target_raw, "/\\")
	when ODIN_OS == .Windows {
		if strings.equal_fold(target, base) {
			return true
		}
		if len(target) > len(base) && (target[len(base)] == '/' || target[len(base)] == '\\') {
			return strings.equal_fold(target[:len(base)], base)
		}
		return false
	} else {
		return target == base || (len(target) > len(base) && (target[len(base)] == '/' || target[len(base)] == '\\') && strings.has_prefix(target, base))
	}
}

@(private)
schema_vfs_read_contained :: proc(rc: ^Ref_Ctx, uri: string, alloc: runtime.Allocator, budget_exceeded: ^bool = nil) -> (raw: []u8, ok: bool) {
	if !strings.has_prefix(uri, "file://") && strings.contains(uri, "://") {
		return nil, false
	}
	meta_alloc := rc.alloc if rc.alloc.procedure != nil else alloc
	path := file_uri_to_path(uri)
	cand, joined := path, ""
	if !filepath.is_abs(path) && rc.dir != "" {
		j, je := filepath.join({rc.dir, path}, meta_alloc)
		if je != nil { return nil, false }
		joined, cand = j, j
	}
	defer if joined != "" { delete(joined, meta_alloc) }

	base := ""
	if rc.dir != "" {
		b, bok := canonical_path_of(rc.dir, meta_alloc)
		if !bok { return nil, false }
		base = b
	}
	defer if base != "" { delete(base, meta_alloc) }

	// Pre-check canonical containment on Unix before opening so paths outside `base` (including FIFOs/devices) are never opened.
	when ODIN_OS != .Windows {
		if base != "" {
			if ap, aerr := os.get_absolute_path(cand, meta_alloc); aerr == nil {
				defer delete(ap, meta_alloc)
				if !path_is_within(base, ap) {
					return nil, false
				}
			} else {
				return nil, false
			}
		}
	}

	// Open once non-blockingly (`O_NONBLOCK | O_CLOEXEC` on Unix so FIFOs/devices cannot block),
	// then verify regular file + canonical symlink-resolved containment on the open fd (TOCTOU-safe).
	open_flags := os.File_Flags{.Read, .Non_Blocking} when ODIN_OS != .Windows else os.O_RDONLY
	tf, terr := os.open(cand, open_flags)
	if terr != nil { return nil, false }
	defer os.close(tf)
	tfi, tferr := os.fstat(tf, meta_alloc)
	if tferr != nil { return nil, false }
	defer os.file_info_delete(tfi, meta_alloc)
	if tfi.type != .Regular {
		return nil, false
	}
	if base != "" {
		if tfi.fullpath == "" || !path_is_within(base, tfi.fullpath) {
			return nil, false
		}
	}
	if rc.budget.memory > 0 && tfi.size > 0 && u64(tfi.size) > rc.budget.memory {
		if budget_exceeded != nil { budget_exceeded^ = true }
		return nil, false
	}
	return read_open_file_heap(tf, cand, int(tfi.size), {}, alloc, rc.budget.memory, budget_exceeded)
}

@(private)
schema_vfs_load_doc :: proc(data: rawptr, uri: string, alloc: runtime.Allocator) -> (doc: tape.Document, owned: bool, found: bool, err: schema.Error) {
	rc := (^Ref_Ctx)(data)
	if !strings.has_prefix(uri, "file://") && strings.contains(uri, "://") {
		return {}, false, false, {}
	}
	path := file_uri_to_path(uri)
	dsp, _, has_fmt := detect_path_format(path)
	te, has_te := engine.entry_of_spec(dsp)
	if !has_fmt || !has_te || (te.id == rc.default_id && !(te.family == .Yaml && rc.yaml_schema_set)) {
		return {}, false, false, {}
	}
	raw, rok := schema_vfs_read_contained(rc, uri, alloc)
	if !rok {
		return {}, false, false, {}
	}
	bo := tape.Options{budget = rc.budget, dups = rc.dups}
	if te.family == .Yaml && rc.yaml_schema_set {
		bo.format = tape.Yaml_Options{dialect = rc.yaml_schema}
	}
	built, berr := engine.build(raw, te.spec, bo, alloc)
	if berr != nil {
		delete(raw, alloc)
		return {}, false, false, schema.Error{
			kind      = .Parse,
			keyword   = strings.clone("$ref", alloc),
			message   = strings.clone("cannot read the text a loader gave", alloc),
			tape_err  = berr,
			owned     = true,
			allocator = alloc,
		}
	}
	if raw_data(built.src) == raw_data(raw) && .Owns_Src not_in built.flags {
		built.flags += {.Owns_Src}
	} else {
		delete(raw, alloc)
	}
	return built, true, true, {}
}

@(private)
schema_vfs_load_bytes :: proc(data: rawptr, uri: string, alloc: runtime.Allocator) -> ([]u8, bool, bool) {
	rc := (^Ref_Ctx)(data)
	raw, ok := schema_vfs_read_contained(rc, uri, alloc)
	if ok { return raw, true, true }
	return nil, false, false
}

// Sniffs XML/stdin schema bytes to distinguish W3C XSD (`<*:schema ... http://www.w3.org/2001/XMLSchema ...>`),
// an XML document with an internal DTD subset (`<!DOCTYPE ... [...]>`), or standalone DTD declarations
// (`<!ELEMENT` / `<!ATTLIST` / `<!ENTITY` / `<!NOTATION`).
@(private = "file")
sniff_xml_schema_kind :: proc(data: []u8) -> (is_xsd, is_dtd: bool) {
	s := string(data)
	i := 0
	if len(s) >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF {
		i = 3
	}
	skip_ws :: #force_inline proc "contextless" (s: string, p: int) -> int {
		j := p
		for j < len(s) && (s[j] == ' ' || s[j] == '\t' || s[j] == '\r' || s[j] == '\n') {
			j += 1
		}
		return j
	}
	for {
		i = skip_ws(s, i)
		if i >= len(s) || s[i] != '<' {
			return false, false
		}
		if strings.has_prefix(s[i:], "<?") {
			end := strings.index(s[i + 2:], "?>")
			if end < 0 { return false, false }
			i += 2 + end + 2
			continue
		}
		if strings.has_prefix(s[i:], "<!--") {
			end := strings.index(s[i + 4:], "-->")
			if end < 0 { return false, false }
			i += 4 + end + 3
			continue
		}
		if strings.has_prefix(s[i:], "<!DOCTYPE") && (i + 9 < len(s)) &&
		   (s[i + 9] == ' ' || s[i + 9] == '\t' || s[i + 9] == '\r' || s[i + 9] == '\n') {
			j := i + 9
			quote := byte(0)
			for j < len(s) {
				c := s[j]
				if quote != 0 {
					if c == quote { quote = 0 }
				} else if c == '"' || c == '\'' {
					quote = c
				} else if c == '[' {
					return false, true
				} else if c == '>' {
					i = j + 1
					break
				}
				j += 1
			}
			if j >= len(s) { return false, false }
			continue
		}
		if strings.has_prefix(s[i:], "<!ELEMENT") || strings.has_prefix(s[i:], "<!ATTLIST") ||
		   strings.has_prefix(s[i:], "<!ENTITY") || strings.has_prefix(s[i:], "<!NOTATION") {
			return false, true
		}
		// Start tag: check `<schema` or `<prefix:schema` with the XSD namespace URI in the opening tag.
		name_start := i + 1
		name_end := name_start
		for name_end < len(s) {
			c := s[name_end]
			if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '>' || c == '/' {
				break
			}
			name_end += 1
		}
		tag := s[name_start:name_end]
		if colon := strings.last_index_byte(tag, ':'); colon >= 0 {
			tag = tag[colon + 1:]
		}
		if tag != "schema" {
			return false, false
		}
		j := name_end
		quote := byte(0)
		for j < len(s) {
			c := s[j]
			if quote != 0 {
				if c == quote { quote = 0 }
			} else if c == '"' || c == '\'' {
				quote = c
			} else if c == '>' {
				break
			}
			j += 1
		}
		open_tag := s[name_end:min(j, len(s))]
		if strings.contains(open_tag, "http://www.w3.org/2001/XMLSchema") {
			return true, false
		}
		return false, false
	}
}

@(private)
compile_schema_file :: proc(o: ^Options, path: string, stderr_w: io.Writer, alloc: runtime.Allocator, stdin_override: Maybe([]u8) = nil) -> (^schema.Compiled, Ref_Ctx, bool) {
	if o.schema_ref != "" && !os.is_dir(o.schema_ref) {
		fmt.wprintf(stderr_w, "stury: error: --schema-ref %s is not a directory\n", o.schema_ref)
		return nil, {}, false
	}
	data: []u8
	rok: bool
	if path == "-" {
		if ov, has_ov := stdin_override.?; has_ov {
			cp, aerr := make([]u8, len(ov), alloc)
			if aerr != nil {
				fmt.wprintln(stderr_w, "stury: error: out of memory")
				return nil, {}, false
			}
			copy(cp, ov)
			data, rok = cp, true
		} else {
			data, rok = read_path_or_stdin(path, true, stderr_w, alloc)
		}
	} else {
		data, rok = read_path_or_stdin(path, false, stderr_w, alloc)
	}
	if !rok { return nil, {}, false }
	given := false // the schema document took `data`, whose bytes its values view
	defer if !given { delete(data, alloc) }

	dir := o.schema_ref if o.schema_ref != "" else filepath.dir(path)
	if dir == "" { dir = "." }
	schema_from := o.command == .Schema && o.schema_verb != .Check && o.has_from
	sp := o.from_spec if schema_from else engine.spec_of_id(.Json)
	if !schema_from {
		if dsp, _, ok := detect_path_format(path); ok { sp = dsp }
	}
	se, _ := engine.entry_of_spec(sp)
	schema_r := engine.schema_reader(se.id)
	default_id := se.id
	if schema_r.format == nil || schema_r.reads == nil || schema_r.reads.build == nil {
		schema_r = engine.schema_reader(.Json)
		default_id = .Json
	}
	rc := Ref_Ctx{
		dir             = dir,
		default_id      = default_id,
		dups            = o.dups,
		budget          = o.budget,
		yaml_schema     = o.yaml_schema,
		yaml_schema_set = o.yaml_schema_set,
		alloc           = alloc,
	}
	base_uri := path
	base_uri_owned := false
	if path != "" && path != "-" {
		if ap, aerr := os.get_absolute_path(path, alloc); aerr == nil {
			base_uri = path_to_file_uri(ap, alloc)
			delete(ap, alloc)
			base_uri_owned = true
		}
	}
	defer if base_uri_owned { delete(base_uri, alloc) }
	sopts := schema.Options{
		format_assert = o.format_assert,
		reader        = schema_r,
		meta          = engine.schema_reader(.Json),
		base          = base_uri,
		loader        = {data = &rc, load_doc = schema_vfs_load_doc, load_bytes = schema_vfs_load_bytes},
		draft         = o.schema_draft,
		dups          = o.dups,
		budget        = o.budget,
	}
	ext := filepath.ext(path)
	is_ddl := strings.equal_fold(ext, ".sql") || strings.equal_fold(ext, ".ddl")
	is_xsd := strings.equal_fold(ext, ".xsd")
	is_dtd := strings.equal_fold(ext, ".dtd")
	if !is_ddl && !is_xsd && !is_dtd && (strings.equal_fold(ext, ".xml") || ext == "" || path == "-") {
		is_xsd, is_dtd = sniff_xml_schema_kind(data)
	}
	if is_ddl || is_xsd || is_dtd {
		d: engine.Schema_Description
		if is_ddl {
			derr: ddl.Error
			d, derr = ddl.compile_description(data, {}, alloc)
			if derr.kind != .None {
				if derr.line > 0 {
					fmt.wprintf(stderr_w, "stury: error: schema %s:%d:%d: %s\n", path, derr.line, derr.col, derr.message)
				} else {
					fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", path, derr.message)
				}
				ddl.error_destroy(&derr)
				return nil, {}, false
			}
		} else {
			xerr: xsd.Error
			if is_xsd {
				xml_sp := engine.spec_of_id(.Xml)
				xdoc, berr := engine.build(data, xml_sp, {budget = o.budget, dups = .Group}, alloc)
				if berr != nil {
					_ = print_tape_error(stderr_w, path, berr, data, xml_sp)
					return nil, {}, false
				}
				d, xerr = xsd.compile_xsd(&xdoc, {budget = o.budget}, alloc)
				tape.destroy_document(&xdoc)
			} else {
				d, xerr = xsd.compile_dtd(data, {budget = o.budget}, alloc)
			}
			if xerr.kind != .None {
				if xerr.line > 0 {
					if xerr.name != "" {
						fmt.wprintf(stderr_w, "stury: error: schema %s:%d:%d: %s (%s)\n", path, xerr.line, xerr.col, xerr.message, xerr.name)
					} else {
						fmt.wprintf(stderr_w, "stury: error: schema %s:%d:%d: %s\n", path, xerr.line, xerr.col, xerr.message)
					}
				} else if xerr.name != "" {
					fmt.wprintf(stderr_w, "stury: error: schema %s: %s (%s)\n", path, xerr.message, xerr.name)
				} else {
					fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", path, xerr.message)
				}
				xsd.error_destroy(&xerr)
				return nil, {}, false
			}
		}
		desc, aerr := new(engine.Schema_Description, alloc)
		if aerr != nil || desc == nil {
			engine.destroy_schema_description(&d)
			fmt.wprintf(stderr_w, "stury: error: schema %s: out of memory\n", path)
			return nil, {}, false
		}
		desc^ = d
		c, cerr := schema.compile_description(desc, sopts, alloc)
		if cerr.kind != .None {
			engine.destroy_schema_description(desc)
			free(desc, alloc)
			fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", path, cerr.message)
			schema.error_destroy(&cerr)
			return nil, {}, false
		}
		c.owns_description = true
		return c, rc, true
	}
	c: ^schema.Compiled
	cerr: schema.Error
	if se.id == .Json {
		c, cerr = schema.compile_text(data, sopts, alloc)
	} else {
		bo := tape.Options{budget = o.budget, dups = o.dups}
		if se.family == .Yaml && o.yaml_schema_set {
			bo.format = tape.Yaml_Options{dialect = o.yaml_schema}
		}
		doc, berr := engine.build(data, sp, bo, alloc)
		if berr != nil {
			_ = print_tape_error(stderr_w, path, berr, data, sp)
			return nil, {}, false
		}
		views_data := raw_data(doc.src) == raw_data(data) && .Owns_Src not_in doc.flags
		c, cerr = schema.compile_owned_document(doc, tape.ROOT, sopts, alloc)
		if c != nil && views_data {
			c.doc.flags += {.Owns_Src}
			given = true
		}
	}
	if cerr.kind != .None {
		err_path := path
		err_data := data
		err_sp := sp
		err_binary := se.binary
		ref_owned: []u8
		defer delete(ref_owned, alloc)
		if len(cerr.file) > 0 && cerr.file != path {
			err_path = cerr.file
			err_data = nil
			err_fs_path := file_uri_to_path(cerr.file)
			if rf, rok2 := schema_vfs_read_contained(&rc, cerr.file, alloc); rok2 {
				ref_owned = rf
				err_data = rf
			} else if !strings.has_prefix(cerr.file, "file://") {
				if rf2, rerr := os.read_entire_file(err_fs_path, alloc); rerr == nil {
					ref_owned = rf2
					err_data = rf2
				}
			}
			if rsp, _, fmt_ok := detect_path_format(err_fs_path); fmt_ok {
				err_sp = rsp
				if rse, ok2 := engine.entry_of_spec(rsp); ok2 {
					err_binary = rse.binary
				}
			}
		}
		if cerr.kind == .Parse && cerr.tape_err != nil {
			_ = print_tape_error(stderr_w, err_path, cerr.tape_err, err_data, err_sp)
		} else if cerr.at != tape.NO_BYTE && !err_binary && len(err_data) > 0 {
			print_located_error(stderr_w, "stury: error: schema", err_path, err_data, cerr.at, cerr.message)
		} else {
			fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", err_path, cerr.message)
		}
		schema.error_destroy(&cerr)
		return nil, {}, false
	}
	return c, rc, true
}

@(private)
commit_file_output :: proc(
	o: ^Options,
	path, display: string,
	orig, data: []u8,
	check_msg: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	changed: ^bool = nil,
	ci_rep: ^CI_Report = nil,
	ci_rule_id := "",
	ci_rule_name := "",
	is_binary := false,
) -> int {
	switch {
	case o.check:
		if !bytes.equal(data, orig) {
			if changed != nil { changed^ = true }
			if ci_rep != nil {
				_ = ci_record_check_diff(ci_rep, ci_rule_id, ci_rule_name, path, display, check_msg, orig, data, is_binary, alloc)
			} else {
				fmt.wprintf(stderr_w, "stury: %s %s\n", display, check_msg)
			}
			return EXIT_FALSY
		}
	case o.in_place:
		if !bytes.equal(data, orig) {
			if err := atomic_write_file(path, data, alloc); err != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not write %s: %s\n", path, os.error_string(err))
				return EXIT_USAGE
			}
			if changed != nil { changed^ = true }
		}
	case !o.diff_preview:
		if !out_stream_bytes(osink, data) { return EXIT_USAGE }
	}
	return EXIT_OK
}

@(private)
report_format_error :: proc(
	ferr: engine.Format_Error,
	display: string,
	src: []u8,
	sp: engine.Spec,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	to_sp: engine.Spec = nil,
	ro: tape.Options = {},
	ci_rep: ^CI_Report = nil,
) -> int {
	switch err in ferr {
	case tape.Error:
		if ci_rep != nil {
			_ = ci_record_tape_error(ci_rep, display, err, src, sp, place_src, place_off)
			return EXIT_RUNTIME
		}
		return print_tape_error(stderr_w, display, err, src, sp, false, place_src, place_off)
	case engine.Write_Error:
		if ioe, is_io := err.(io.Error); is_io {
			osink.failed, osink.io_err = true, ioe
			return EXIT_USAGE
		}
		msg: string
		if _, is_ref := err.(engine.Write_Refused); is_ref && sp != nil && len(src) > 0 {
			if doc, berr := engine.build(src, sp, ro, alloc); berr == nil {
				defer tape.destroy_document(&doc)
				msg = write_error_string_ctx(err, &doc, to_sp, alloc)
			}
		}
		if msg == "" {
			msg = write_error_string_ctx(err, nil, to_sp, alloc)
		}
		if ci_rep != nil {
			_ = ci_report_push(ci_rep, {
				code       = "fmt.error",
				rule_name  = "Format write error",
				level      = .Error,
				file       = display,
				detail_key = msg,
				message    = msg,
				exit_code  = EXIT_RUNTIME,
			})
		} else {
			fmt.wprintf(stderr_w, "stury: error (%s): %s\n", display, msg)
		}
		delete(msg, alloc)
		return EXIT_RUNTIME
	}
	return EXIT_RUNTIME
}

@(private)
write_doc_line :: proc(osink: ^Out_Stream, doc: ^tape.Document, sp: engine.Spec, wopts: engine.Write_Options, alloc: runtime.Allocator) -> bool {
	if _, err := engine.write_to(out_stream_writer(osink), doc, sp, wopts, alloc); err != nil {
		if ioe, is_io := err.(io.Error); is_io {
			osink.failed, osink.io_err = true, ioe
		}
		return false
	}
	nl := [1]u8{'\n'}
	return out_stream_write(osink, nl[:])
}

// ---- Shared Multi-File Parallel Wave Helpers ----

@(private)
paths_contain_stdin :: proc "contextless" (paths: []string) -> bool {
	for p in paths {
		if p == "-" { return true }
	}
	return false
}

@(private)
Par_File_Buffers :: struct {
	out_buf: bytes.Buffer,
	err_sb:  strings.Builder,
	ci:      CI_Report,
	has_ci:  bool,
}

@(private)
par_file_buffers_init :: proc(b: ^Par_File_Buffers, lalloc: runtime.Allocator, ci_proto: ^CI_Report, suite_name, base_dir: string) {
	bytes.buffer_init_allocator(&b.out_buf, 0, 0, lalloc)
	b.err_sb = strings.builder_make(lalloc)
	if ci_proto != nil {
		b.has_ci = true
		ci_report_init(&b.ci, lalloc, suite_name, base_dir)
		b.ci.keep_snippets = ci_proto.keep_snippets
	}
}

@(private)
par_file_buffers_reset :: proc(b: ^Par_File_Buffers) {
	bytes.buffer_reset(&b.out_buf)
	strings.builder_reset(&b.err_sb)
	if b.has_ci { ci_report_reset(&b.ci) }
}

@(private)
par_file_buffers_destroy :: proc(b: ^Par_File_Buffers) {
	bytes.buffer_destroy(&b.out_buf)
	strings.builder_destroy(&b.err_sb)
	if b.has_ci { ci_report_destroy(&b.ci) }
}

// Flushes one wave slot's buffered stdout and stderr in order on the coordinator thread.
// Returns `false` if writing to `osink` failed.
@(private)
par_file_buffers_flush_io :: proc(b: ^Par_File_Buffers, osink: ^Out_Stream, stderr_w: io.Writer) -> bool {
	if bytes.buffer_length(&b.out_buf) > 0 {
		if !out_stream_write(osink, bytes.buffer_to_bytes(&b.out_buf)) {
			return false
		}
	}
	if strings.builder_len(b.err_sb) > 0 && stderr_w.procedure != nil {
		_, _ = io.write_string(stderr_w, strings.to_string(b.err_sb))
	}
	return true
}

@(private)
par_file_buffers_merge_ci :: proc(b: ^Par_File_Buffers, ci_ptr: ^CI_Report, path: string) -> bool {
	if ci_ptr == nil { return true }
	if len(b.ci.findings) > 0 || b.ci.oom {
		_ = ci_report_merge(ci_ptr, &b.ci)
	}
	_ = ci_report_add_target(ci_ptr, path, "<stdin>")
	return !ci_ptr.oom
}
