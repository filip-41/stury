package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:unicode/utf8"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/ddl"
import "stury:lib/schema/model"
import "stury:lib/schema/schema"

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
	if _, err := strings.write_string(&sb, base); err != nil { strings.builder_destroy(&sb); return "", false }
	if _, err := strings.write_byte(&sb, '/'); err != nil { strings.builder_destroy(&sb); return "", false }
	for i := 0; i < len(token); i += 1 {
		switch token[i] {
		case '~':
			if _, err := strings.write_string(&sb, "~0"); err != nil { strings.builder_destroy(&sb); return "", false }
		case '/':
			if _, err := strings.write_string(&sb, "~1"); err != nil { strings.builder_destroy(&sb); return "", false }
		case:
			if _, err := strings.write_byte(&sb, token[i]); err != nil { strings.builder_destroy(&sb); return "", false }
		}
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
append_escaped_ptr_seg :: proc(sb: ^strings.Builder, seg: string) {
	strings.write_byte(sb, '/')
	for i := 0; i < len(seg); i += 1 {
		switch seg[i] {
		case '~': strings.write_string(sb, "~0")
		case '/': strings.write_string(sb, "~1")
		case:     strings.write_byte(sb, seg[i])
		}
	}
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
			key_ok := false
			if ck != tape.NO_NODE {
				room := max(tape.text_room(&doc, ck), 1)
				kbuf, kerr := make([]u8, room, alloc)
				if kerr != nil { return src, false }
				if ks, tok := tape.node_text(&doc, ck, kbuf); tok {
					if engine.token_tape_take(&tt, .Key, ks) == nil {
						append_escaped_ptr_seg(&ptr_sb, ks)
						key_ok = true
					}
				}
				delete(kbuf, alloc)
			} else if f.it.keys_n != 0 {
				kt := tape.cell_key(r, f.it)
				room := max(tape.text_room(&doc, kt), 1)
				kbuf, kerr := make([]u8, room, alloc)
				if kerr != nil { return src, false }
				if ks, tok := tape.node_text(&doc, kt, kbuf); tok {
					if engine.token_tape_take(&tt, .Key, ks) == nil {
						append_escaped_ptr_seg(&ptr_sb, ks)
						key_ok = true
					}
				}
				delete(kbuf, alloc)
			}
			if !key_ok { return src, false }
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
	popts := model.Problem_Opts{redact_paths = redact_paths}
	ok := engine.token_tape_take(&tt, .Object, "") == nil &&
		tt_kv(&tt, "title", .String, "Invalid input") &&
		tt_kv(&tt, "status", .Number, "422") &&
		engine.token_tape_take(&tt, .Key, "errors") == nil &&
		engine.token_tape_take(&tt, .Array, "") == nil
	for e, idx in me {
		if !ok { break }
		msg: string
		if len(redact_paths) > 0 && pointer_matches_redact(e.pointer, redact_paths) {
			msg, _ = model.entry_message(e, alloc, popts)
		} else if idx < len(entries) {
			msg, _ = schema.error_message(entries[idx], alloc)
		} else {
			msg, _ = model.entry_message(e, alloc, popts)
		}
		ok = engine.token_tape_take(&tt, .Object, "") == nil &&
			tt_kv(&tt, "pointer", .String, e.pointer) &&
			tt_kv(&tt, "code", .String, model.error_code(e.kind)) &&
			tt_kv(&tt, "message", .String, msg) &&
			engine.token_tape_take(&tt, .Close, "") == nil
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
	dir:   string,
	alloc: runtime.Allocator,
}

@(private = "file")
path_to_file_uri :: proc(ap: string, alloc: runtime.Allocator) -> string {
	norm, was_alloc := strings.replace_all(ap, "\\", "/", alloc)
	defer if was_alloc { delete(norm, alloc) }
	if len(norm) > 0 && norm[0] == '/' {
		return strings.concatenate({"file://", norm}, alloc)
	}
	return strings.concatenate({"file:///", norm}, alloc)
}

@(private = "file")
file_uri_to_path :: proc(uri: string) -> string {
	path := uri[len("file://"):] if strings.has_prefix(uri, "file://") else uri
	when ODIN_OS == .Windows {
		if len(path) >= 3 && path[0] == '/' && path[2] == ':' {
			return path[1:]
		}
	}
	return path
}

@(private = "file")
schema_vfs_load_bytes :: proc(data: rawptr, uri: string, alloc: runtime.Allocator) -> ([]u8, bool, bool) {
	rc := (^Ref_Ctx)(data)
	if !strings.has_prefix(uri, "file://") && strings.contains(uri, "://") {
		return nil, false, false
	}
	path := file_uri_to_path(uri)
	cand, joined := path, ""
	if !filepath.is_abs(path) && rc.dir != "" {
		j, je := filepath.join({rc.dir, path}, alloc)
		if je != nil { return nil, false, false }
		joined, cand = j, j
	}
	defer if joined != "" { delete(joined, alloc) }
	if rc.dir != "" {
		ad, de := os.get_absolute_path(rc.dir, alloc)
		ac, ce := os.get_absolute_path(cand, alloc)
		defer if de == nil { delete(ad, alloc) }
		defer if ce == nil { delete(ac, alloc) }
		if de != nil || ce != nil { return nil, false, false }
		base, target := strings.trim_right(ad, "/\\"), strings.trim_right(ac, "/\\")
		if !(target == base || (len(target) > len(base) && (target[len(base)] == '/' || target[len(base)] == '\\') && strings.has_prefix(target, base))) {
			return nil, false, false
		}
	}
	raw, rerr := os.read_entire_file_from_path(cand, alloc)
	if rerr == nil { return raw, true, true }
	return nil, false, false
}

@(private)
compile_schema_file :: proc(o: ^Options, path: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> (^schema.Compiled, Ref_Ctx, bool) {
	if o.schema_ref != "" && !os.is_dir(o.schema_ref) {
		fmt.wprintf(stderr_w, "stury: error: --schema-ref %s is not a directory\n", o.schema_ref)
		return nil, {}, false
	}
	data, rok := read_path_or_stdin(path, false, stderr_w, alloc)
	if !rok { return nil, {}, false }
	given := false // the schema document took `data`, whose bytes its values view
	defer if !given { delete(data, alloc) }

	dir := o.schema_ref if o.schema_ref != "" else filepath.dir(path)
	if dir == "" { dir = "." }
	rc := Ref_Ctx{dir = dir, alloc = alloc}
	sp := o.from_spec if (o.command == .Schema && o.has_from) else engine.spec_of_id(.Json)
	if !(o.command == .Schema && o.has_from) {
		if dsp, _, ok := detect_path_format(path); ok { sp = dsp }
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
		reader        = engine.schema_reader(.Json),
		base          = base_uri,
		loader        = {data = &rc, load_bytes = schema_vfs_load_bytes},
		draft         = o.schema_draft,
		dups          = o.dups,
		budget        = o.budget,
	}
	ext := filepath.ext(path)
	if strings.equal_fold(ext, ".sql") || strings.equal_fold(ext, ".ddl") {
		d, derr := ddl.compile_description(data, {}, alloc)
		if derr.kind != .None {
			if derr.line > 0 {
				fmt.wprintf(stderr_w, "stury: error: schema %s:%d:%d: %s\n", path, derr.line, derr.col, derr.message)
			} else {
				fmt.wprintf(stderr_w, "stury: error: schema %s: %s\n", path, derr.message)
			}
			ddl.error_destroy(&derr)
			return nil, {}, false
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
	se, _ := engine.entry_of_spec(sp)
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
			if rf, rerr := os.read_entire_file(cerr.file, alloc); rerr == nil {
				ref_owned = rf
				err_data = rf
			}
			if rsp, _, fmt_ok := detect_path_format(cerr.file); fmt_ok {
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
commit_file_output :: proc(o: ^Options, path, display: string, orig, data: []u8, check_msg: string, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	switch {
	case o.check:
		if !bytes.equal(data, orig) {
			fmt.wprintf(stderr_w, "stury: %s %s\n", display, check_msg)
			return EXIT_FALSY
		}
	case o.in_place:
		if !bytes.equal(data, orig) {
			if err := atomic_write_file(path, data, alloc); err != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not write %s: %s\n", path, os.error_string(err))
				return EXIT_USAGE
			}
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
) -> int {
	switch err in ferr {
	case tape.Error:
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
		fmt.wprintf(stderr_w, "stury: error (%s): %s\n", display, msg)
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
