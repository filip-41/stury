package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "stury:engine"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Cold standalone CLI for `stury db <action>`:
//   init, put, get, edit, rm, mv, ls, stat, compact, sync, export, index, query, search

@(private = "file", optimization_mode = "favor_size")
db_report_err :: proc(stderr_w: io.Writer, action: string, err: ^stury.Store_Error) -> int {
	msg := err.message if len(err.message) > 0 else "store operation failed"
	fmt.wprintf(stderr_w, "stury: db %s: %s\n", action, msg)
	#partial switch err.kind {
	case .Compile_Error:
		return EXIT_COMPILE
	case .Invalid_Path, .Invalid_Option, .Alias_Conflict, .IO_Error:
		return EXIT_USAGE
	case:
		return EXIT_RUNTIME
	}
}

@(private = "file", optimization_mode = "favor_size")
db_flush_stdout :: proc(osink: ^Out_Stream, stderr_w: io.Writer) -> int {
	if !out_stream_flush(osink) {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_OK
}

@(private = "file", optimization_mode = "favor_size")
db_open_store :: proc(
	vtable: tape.Store_IO,
	action: string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (store: stury.Store, code: int, ok: bool) {
	st, oerr := stury.store_open(vtable, alloc)
	if oerr.kind != .None {
		defer stury.store_error_destroy(&oerr)
		return {}, db_report_err(stderr_w, action, &oerr), false
	}
	return st, EXIT_OK, true
}

@(private = "file", optimization_mode = "favor_size")
db_emit_structured_json :: proc(
	o: ^Options,
	json_bytes: []u8,
	disp: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	json_sp := engine.spec_of_id(.Json)
	doc, berr := engine.build(json_bytes, json_sp, {}, alloc)
	if berr != nil {
		_ = print_tape_error(stderr_w, disp, berr, json_bytes, json_sp)
		return EXIT_RUNTIME
	}
	defer tape.destroy_document(&doc)

	if o.to_render != .None {
		if werr := write_doc_render_to(out_stream_writer(osink), &doc, o.to_render, cli_render_opts(o), alloc); werr != nil {
			return report_format_error(werr, disp, json_bytes, json_sp, osink, stderr_w, alloc, ref_doc = &doc)
		}
		return db_flush_stdout(osink, stderr_w)
	}

	to_sp := o.to_spec if o.has_to else json_sp
	wopts := make_write_opts(o, to_sp, o.indent)
	to_is_binary := false
	if to_e, ok := engine.entry_of_spec(to_sp); ok {
		to_is_binary = to_e.binary
	}
	out_bytes, _, werr := engine.write(&doc, to_sp, wopts, alloc)
	if werr != nil {
		return report_format_error(werr, disp, json_bytes, json_sp, osink, stderr_w, alloc, ref_doc = &doc)
	}
	defer delete(out_bytes, alloc)
	if len(out_bytes) == 0 {
		return db_flush_stdout(osink, stderr_w)
	}
	wrote := out_stream_bytes(osink, out_bytes) if (to_is_binary || o.to_jcs || wopts.framing != .None) else out_stream_bytes_nl(osink, out_bytes)
	if !wrote {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return db_flush_stdout(osink, stderr_w)
}

@(private = "file", optimization_mode = "favor_size")
db_read_input_bytes :: proc(
	action: string,
	src_path: string,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (data: []u8, owned: bool, ok: bool) {
	if src_path == "" || src_path == "-" {
		if ov, has_ov := stdin_override.?; has_ov {
			return ov, false, true
		}
		raw, rerr := os.read_entire_file_from_file(os.stdin, alloc)
		if rerr != nil {
			fmt.wprintf(stderr_w, "stury: db %s: failed to read stdin: %s\n", action, format_os_error(rerr))
			return nil, false, false
		}
		return raw, true, true
	}
	raw, rerr := os.read_entire_file_from_path(src_path, alloc)
	if rerr != nil {
		fmt.wprintf(stderr_w, "stury: db %s: cannot read %s: %s\n", action, src_path, format_os_error(rerr))
		return nil, false, false
	}
	return raw, true, true
}

@(private, optimization_mode = "favor_size")
run_db :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx,
) -> int {
	if len(o.files) < 1 {
		fmt.wprintln(stderr_w, "stury: db requires a store path")
		return EXIT_USAGE
	}
	store_dir := o.files[0]

	os_io: host.OS_Store_IO
	vtable, io_err := host.os_store_io_init(&os_io, store_dir, alloc)
	if io_err != .None {
		fmt.wprintf(stderr_w, "stury: db: invalid store path %q\n", store_dir)
		return EXIT_USAGE
	}
	defer host.os_store_io_destroy(&os_io)

	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)

	switch o.db_action {
	case .None:
		fmt.wprintln(stderr_w, "stury: db requires an action (init, put, get, edit, rm, mv, ls, stat, compact, sync, export, index, query, search)")
		return EXIT_USAGE

	case .Init:
		st, err := stury.store_init(vtable, alloc)
		if err.kind != .None {
			defer stury.store_error_destroy(&err)
			return db_report_err(stderr_w, "init", &err)
		}
		stury.store_close(&st)
		return EXIT_OK

	case .Put:
		store, code, ok_s := db_open_store(vtable, "put", stderr_w, alloc)
		if !ok_s { return code }
		defer stury.store_close(&store)

		logical_path := o.files[1]
		input_arg := o.files[2] if len(o.files) >= 3 else "-"
		raw, owned, ok := db_read_input_bytes("put", input_arg, stdin_override, stderr_w, alloc)
		if !ok {
			return EXIT_USAGE
		}
		defer if owned { delete(raw, alloc) }

		popts := stury.Store_Put_Options {
			spec        = o.from_spec if o.has_from else nil,
			framing     = o.from_framing,
			has_framing = o.has_from,
			alias       = o.db_alias,
			tags        = o.db_tags[:],
			keep_raw    = o.db_keep_raw,
			infer       = o.infer,
			no_header   = o.dsv_in.no_header,
			delimiter   = o.dsv_in.delimiter,
			dups        = o.dups,
			budget      = o.budget,
		}
		// Fall back to `input_arg` extension for format detection when `logical_path` has no known extension.
		if !o.has_from && input_arg != "" && input_arg != "-" {
			if _, _, lok := engine.format_of_path(logical_path); !lok {
				if ife, ifr, iok := engine.format_of_path(input_arg); iok {
					popts.spec = ife.spec
					popts.framing = ifr
					popts.has_framing = true
				}
			}
		}
		_, perr := stury.store_put(&store, logical_path, raw, popts)
		if perr.kind != .None {
			defer stury.store_error_destroy(&perr)
			return db_report_err(stderr_w, "put", &perr)
		}
		return EXIT_OK

	case .Get:
		store, code, ok_s := db_open_store(vtable, "get", stderr_w, alloc)
		if !ok_s { return code }
		defer stury.store_close(&store)

		ref := o.files[1]
		if o.to_render != .None {
			rmode := engine.Render_Mode.Table if o.to_render == .Table else engine.Render_Mode.Markdown
			rendered, rerr := stury.store_render_entry(&store, ref, rmode, cli_render_opts(o), alloc, o.budget)
			if rerr.kind != .None {
				defer stury.store_error_destroy(&rerr)
				return db_report_err(stderr_w, "get", &rerr)
			}
			defer delete(rendered, alloc)
			if !out_stream_bytes(&osink, rendered) {
				return report_stdout_error(stderr_w, osink.io_err)
			}
			return db_flush_stdout(&osink, stderr_w)
		}

		// Guard binary output to a TTY when retrieving in native origin format (no `--to`).
		if !o.has_to && o.stdout_is_tty {
			st, serr := stury.store_stat(&store, ref, alloc)
			if serr.kind != .None {
				defer stury.store_error_destroy(&serr)
				return db_report_err(stderr_w, "get", &serr)
			}
			defer stury.store_stat_destroy(&st)
			if oe, ok := engine.entry_of_tape_id(st.file.origin_format); ok && oe.binary {
				fmt.wprintf(stderr_w, "stury: refusing to write binary %s output to a terminal; redirect stdout or pipe to a file/command\n", oe.name)
				return EXIT_USAGE
			}
		}

		data: []u8
		gerr: stury.Store_Error
		add_nl := false
		if o.has_to {
			wopts := make_write_opts(o, o.to_spec, o.indent)
			data, gerr = stury.store_get_formatted(&store, ref, o.to_spec, wopts, alloc, o.budget)
			if gerr.kind != .None {
				defer stury.store_error_destroy(&gerr)
				return db_report_err(stderr_w, "get", &gerr)
			}
			if te, ok := engine.entry_of_spec(o.to_spec); ok && !te.binary && !o.to_jcs && wopts.framing == .None {
				add_nl = len(data) > 0 && data[len(data) - 1] != '\n'
			}
		} else {
			data, gerr = stury.store_get(&store, ref, nil, alloc, o.budget)
			if gerr.kind != .None {
				defer stury.store_error_destroy(&gerr)
				return db_report_err(stderr_w, "get", &gerr)
			}
		}
		defer delete(data, alloc)

		wrote := out_stream_bytes_nl(&osink, data) if add_nl else out_stream_bytes(&osink, data)
		if !wrote {
			return report_stdout_error(stderr_w, osink.io_err)
		}
		return db_flush_stdout(&osink, stderr_w)

	case .Edit:
		store, code, ok_s := db_open_store(vtable, "edit", stderr_w, alloc)
		if !ok_s { return code }
		defer stury.store_close(&store)

		ref := o.files[1]
		expr_arg := o.files[2]
		expr := expr_arg
		expr_owned := false
		if o.from_file {
			raw, owned, ok := db_read_input_bytes("edit", expr_arg, stdin_override, stderr_w, alloc)
			if !ok { return EXIT_USAGE }
			expr = string(raw)
			expr_owned = owned
		}
		defer if expr_owned { delete(expr, alloc) }

		eerr := stury.store_edit(&store, ref, expr, {is_sq = o.sq, budget = o.budget})
		if eerr.kind != .None {
			defer stury.store_error_destroy(&eerr)
			return db_report_err(stderr_w, "edit", &eerr)
		}
		return EXIT_OK

	case .Rm:
		store, code, ok_s := db_open_store(vtable, "rm", stderr_w, alloc)
		if !ok_s { return code }
		defer stury.store_close(&store)

		rerr := stury.store_rm(&store, o.files[1])
		if rerr.kind != .None {
			defer stury.store_error_destroy(&rerr)
			return db_report_err(stderr_w, "rm", &rerr)
		}
		return EXIT_OK

	case .Mv:
		store, code, ok_s := db_open_store(vtable, "mv", stderr_w, alloc)
		if !ok_s { return code }
		defer stury.store_close(&store)

		merr := stury.store_mv(&store, o.files[1], o.files[2], o.db_alias)
		if merr.kind != .None {
			defer stury.store_error_destroy(&merr)
			return db_report_err(stderr_w, "mv", &merr)
		}
		return EXIT_OK

	case .Ls:
		store, code, ok_s := db_open_store(vtable, "ls", stderr_w, alloc)
		if !ok_s { return code }
		defer stury.store_close(&store)

		entries, lerr := stury.store_ls(&store, {prefix = o.db_prefix, compiled_globs = o.globs[:]}, alloc)
		if lerr.kind != .None {
			defer stury.store_error_destroy(&lerr)
			return db_report_err(stderr_w, "ls", &lerr)
		}
		defer stury.store_destroy_entries(entries, alloc)

		json_bytes, jerr := stury.store_ls_json(entries, alloc)
		if jerr != nil {
			fmt.wprintln(stderr_w, "stury: db ls: out of memory")
			return EXIT_RUNTIME
		}
		defer delete(json_bytes, alloc)
		return db_emit_structured_json(o, json_bytes, store_dir, &osink, stderr_w, alloc)

	case .Stat:
		store, code, ok_s := db_open_store(vtable, "stat", stderr_w, alloc)
		if !ok_s { return code }
		defer stury.store_close(&store)

		ref := o.files[1] if len(o.files) >= 2 else ""
		st, serr := stury.store_stat(&store, ref, alloc)
		if serr.kind != .None {
			defer stury.store_error_destroy(&serr)
			return db_report_err(stderr_w, "stat", &serr)
		}
		defer stury.store_stat_destroy(&st)

		json_bytes, jerr := stury.store_stat_json(&st, alloc)
		if jerr != nil {
			fmt.wprintln(stderr_w, "stury: db stat: out of memory")
			return EXIT_RUNTIME
		}
		defer delete(json_bytes, alloc)
		return db_emit_structured_json(o, json_bytes, store_dir, &osink, stderr_w, alloc)

	case .Compact:
		store, code, ok_s := db_open_store(vtable, "compact", stderr_w, alloc)
		if !ok_s { return code }
		defer stury.store_close(&store)

		stats, cerr := stury.store_compact(&store)
		if cerr.kind != .None {
			defer stury.store_error_destroy(&cerr)
			return db_report_err(stderr_w, "compact", &cerr)
		}
		sb := strings.builder_make(0, 128, alloc)
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '{')
		fmt.sbprintf(&sb, `"blobs_removed":%d,"indexes_removed":%d,"indexes_merged":%d,"temps_removed":%d,"bytes_reclaimed":%d`,
			stats.blobs_removed, stats.indexes_removed, stats.indexes_merged, stats.temps_removed, stats.bytes_reclaimed)
		strings.write_byte(&sb, '}')
		return db_emit_structured_json(o, sb.buf[:], store_dir, &osink, stderr_w, alloc)

	case .Sync:
		return run_db_sync(o, vtable, store_dir, &osink, stderr_w, alloc)

	case .Export:
		return run_db_export(o, vtable, store_dir, &osink, stderr_w, alloc)

	case .Index:
		return run_db_index(o, vtable, store_dir, &osink, stderr_w, alloc)

	case .Query:
		return run_db_query(o, stdin_override, vtable, store_dir, &osink, stderr_w, alloc)

	case .Search:
		return run_db_search(o, vtable, store_dir, &osink, stderr_w, alloc)
	}
	return EXIT_USAGE
}

@(private = "file", optimization_mode = "favor_size")
db_sync_rel_posix :: proc(root_dir, full_path: string, alloc: runtime.Allocator) -> (rel: string, ok: bool) {
	base := strings.trim_right(root_dir, "/\\")
	rest := full_path
	if len(base) > 0 && strings.has_prefix(rest, base) {
		rest = rest[len(base):]
	}
	rest = strings.trim_left(rest, "/\\")
	if len(rest) == 0 {
		return "", false
	}
	if strings.index_byte(rest, '\\') < 0 {
		cl, cerr := strings.clone(rest, alloc)
		return cl, cerr == nil
	}
	out, was_alloc := strings.replace_all(rest, "\\", "/", alloc)
	if !was_alloc {
		cl, cerr := strings.clone(out, alloc)
		return cl, cerr == nil
	}
	return out, true
}

@(private, optimization_mode = "favor_size")
db_path_inside_dir :: proc(child_abs, parent_abs: string) -> bool {
	if len(parent_abs) == 0 || len(child_abs) < len(parent_abs) {
		return false
	}
	when ODIN_OS == .Windows {
		if !strings.equal_fold(child_abs[:len(parent_abs)], parent_abs) {
			return false
		}
	} else {
		if child_abs[:len(parent_abs)] != parent_abs {
			return false
		}
	}
	if len(child_abs) == len(parent_abs) {
		return true
	}
	sep := child_abs[len(parent_abs)]
	return sep == '/' || sep == '\\'
}

// Resolves `target` (walking up to the nearest existing ancestor when `target` does not exist yet)
// and returns true if it falls inside `dir`.
@(private, optimization_mode = "favor_size")
db_path_resolves_inside :: proc(target, dir: string, alloc: runtime.Allocator) -> bool {
	resolve_any :: proc(p: string, alloc: runtime.Allocator) -> (res: string, ok: bool) {
		if ca, cok := canonical_path_of(p, alloc); cok {
			return ca, true
		}
		// Walk up to existing parent directory so symlinks on parent components are resolved.
		trimmed := strings.trim_right(p, "/\\")
		if len(trimmed) == 0 {
			return canonical_path_of("/", alloc)
		}
		if slash := strings.last_index_any(trimmed, "/\\"); slash > 0 {
			parent := trimmed[:slash]
			leaf := trimmed[slash + 1:]
			if p_canon, pok := resolve_any(parent, alloc); pok {
				defer delete(p_canon, alloc)
				base := strings.trim_right(p_canon, "/\\")
				joined, jerr := strings.concatenate({base, "/", leaf}, alloc)
				return joined, jerr == nil
			}
		} else if slash == 0 {
			leaf := trimmed[1:]
			if p_canon, pok := canonical_path_of("/", alloc); pok {
				defer delete(p_canon, alloc)
				base := strings.trim_right(p_canon, "/\\")
				joined, jerr := strings.concatenate({base, "/", leaf}, alloc)
				return joined, jerr == nil
			}
		} else {
			if p_canon, pok := canonical_path_of(".", alloc); pok {
				defer delete(p_canon, alloc)
				base := strings.trim_right(p_canon, "/\\")
				joined, jerr := strings.concatenate({base, "/", trimmed}, alloc)
				return joined, jerr == nil
			}
		}
		if aa, aerr := os.get_absolute_path(p, alloc); aerr == nil {
			return aa, true
		}
		return "", false
	}
	dir_abs, dok := resolve_any(dir, alloc)
	if !dok { return false }
	defer delete(dir_abs, alloc)
	tgt_abs, tok := resolve_any(target, alloc)
	if !tok { return false }
	defer delete(tgt_abs, alloc)
	dir_norm := strings.trim_right(dir_abs, "/\\")
	tgt_norm := strings.trim_right(tgt_abs, "/\\")
	if len(dir_norm) == 0 {
		return len(tgt_abs) > 0 && (tgt_abs[0] == '/' || tgt_abs[0] == '\\')
	}
	return db_path_inside_dir(tgt_norm, dir_norm)
}

@(private = "file", optimization_mode = "favor_size")
db_sync_read_file :: proc(_: rawptr, source_path: string, alloc: runtime.Allocator) -> (data: []u8, ok: bool) {
	raw, rerr := os.read_entire_file_from_path(source_path, alloc)
	if rerr != nil {
		return nil, false
	}
	return raw, true
}

@(private = "file", optimization_mode = "favor_size")
run_db_sync :: proc(
	o: ^Options,
	vtable: tape.Store_IO,
	store_dir: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	sync_dir := o.files[1]
	if !os.is_dir(sync_dir) {
		fmt.wprintf(stderr_w, "stury: db sync: %q is not an accessible directory\n", sync_dir)
		return EXIT_USAGE
	}

	store, code, ok_s := db_open_store(vtable, "sync", stderr_w, alloc)
	if !ok_s { return code }
	defer stury.store_close(&store)

	roots := [1]string{sync_dir}
	wr := walk_paths(roots[:], o.globs[:], false, nil, .Single, !o.no_ignore, alloc, cfg = o.project_config)
	defer walk_result_destroy(&wr)

	if len(wr.unlisted) > 0 {
		for bad_dir, uerr in wr.unlisted {
			fmt.wprintf(stderr_w, "stury: db sync: cannot read directory %s: %s\n", bad_dir, format_os_error(uerr))
		}
		return EXIT_USAGE
	}

	store_abs := ""
	store_abs_owned := false
	if ca, ok := canonical_path_of(store_dir, alloc); ok {
		store_abs = strings.trim_right(ca, "/\\")
		store_abs_owned = true
	} else if aa, aerr := os.get_absolute_path(store_dir, alloc); aerr == nil {
		store_abs = strings.trim_right(aa, "/\\")
		store_abs_owned = true
	}
	defer if store_abs_owned { delete(store_abs, alloc) }

	entries := make([dynamic]stury.Store_Sync_Entry, 0, len(wr.files), alloc)
	rel_owned := make([dynamic]string, 0, len(wr.files), alloc)
	defer {
		for r in rel_owned { delete(r, alloc) }
		delete(rel_owned)
		delete(entries)
	}

	for wp in wr.files {
		if wp in wr.unlisted {
			continue
		}
		if len(store_abs) > 0 {
			if ca, ok := canonical_path_of(wp, alloc); ok {
				inside := db_path_inside_dir(ca, store_abs)
				delete(ca, alloc)
				if inside { continue }
			} else if aa, aerr := os.get_absolute_path(wp, alloc); aerr == nil {
				inside := db_path_inside_dir(aa, store_abs)
				delete(aa, alloc)
				if inside { continue }
			}
		}
		rel, rok := db_sync_rel_posix(sync_dir, wp, alloc)
		if !rok {
			continue
		}
		fi, serr := os.stat(wp, alloc)
		if serr != nil {
			delete(rel, alloc)
			fmt.wprintf(stderr_w, "stury: db sync: cannot stat %s: %s\n", wp, format_os_error(serr))
			return EXIT_USAGE
		}
		sz := u64(max(fi.size, 0))
		mt := fi.modification_time._nsec
		os.file_info_delete(fi, alloc)

		append(&rel_owned, rel)
		append(&entries, stury.Store_Sync_Entry{
			logical_path = rel,
			source_path  = wp,
			mtime_ns     = mt,
			size         = sz,
		})
	}

	stats, syerr := stury.store_sync(&store, entries[:], {
		delete_missing = o.db_delete,
		force          = o.db_force,
		keep_raw       = o.db_keep_raw,
		infer          = o.infer,
		compiled_globs = o.globs[:],
		budget         = o.budget,
		read_file      = db_sync_read_file,
	})
	if syerr.kind != .None {
		defer stury.store_error_destroy(&syerr)
		return db_report_err(stderr_w, "sync", &syerr)
	}

	sb := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	fmt.sbprintf(&sb, `"added":%d,"updated":%d,"unchanged":%d,"deleted":%d`,
		stats.added, stats.updated, stats.unchanged, stats.deleted)
	strings.write_byte(&sb, '}')
	return db_emit_structured_json(o, sb.buf[:], store_dir, osink, stderr_w, alloc)
}

@(private = "file")
Db_Export_Ctx :: struct {
	root_canon: string,
	stderr_w:   io.Writer,
	alloc:      runtime.Allocator,
}

// Rejects any symlink along every path component of `rel_path`, verifies resolved parent dir stays
// strictly inside `ctx.root_canon`, and writes atomically via temp file + rename.
@(private = "file", optimization_mode = "favor_size")
db_export_write_file :: proc(raw: rawptr, rel_path: string, data: []u8) -> tape.Store_IO_Error {
	ctx := (^Db_Export_Ctx)(raw)
	if ctx == nil || len(ctx.root_canon) == 0 || !tape.store_rel_path_valid(rel_path, false) {
		return .Invalid_Path
	}
	alloc := ctx.alloc

	// Walk every component of `rel_path`, rejecting symlinks before creating/traversing directories.
	cur_buf := strings.builder_make(0, len(ctx.root_canon) + 1 + len(rel_path), alloc)
	defer strings.builder_destroy(&cur_buf)
	strings.write_string(&cur_buf, ctx.root_canon)

	rest := rel_path
	for len(rest) > 0 {
		slash := strings.index_byte(rest, '/')
		is_dir_part := slash >= 0
		part := rest[:slash] if is_dir_part else rest
		rest = rest[slash + 1:] if is_dir_part else ""

		strings.write_byte(&cur_buf, '/')
		strings.write_string(&cur_buf, part)
		cur_path := strings.to_string(cur_buf)

		if fi, lerr := os.lstat(cur_path, alloc); lerr == nil {
			ft := fi.type
			os.file_info_delete(fi, alloc)
			if ft == .Symlink {
				return .Permission
			}
			if is_dir_part && ft != .Directory {
				return .Not_Dir
			}
			if !is_dir_part && ft == .Directory {
				return .Is_Dir
			}
		} else if is_dir_part {
			if derr := os.make_directory(cur_path); derr != nil {
				return .IO_Failed
			}
			if fi2, lerr2 := os.lstat(cur_path, alloc); lerr2 == nil {
				ft2 := fi2.type
				os.file_info_delete(fi2, alloc)
				if ft2 == .Symlink || ft2 != .Directory {
					return .Permission
				}
			} else {
				return .IO_Failed
			}
		}
	}

	full := strings.to_string(cur_buf)
	parent_dir := ctx.root_canon
	if slash := strings.last_index_byte(full, '/'); slash > 0 {
		parent_dir = full[:slash]
	}
	if p_canon, pok := canonical_path_of(parent_dir, alloc); pok {
		inside := db_path_inside_dir(strings.trim_right(p_canon, "/\\"), ctx.root_canon)
		delete(p_canon, alloc)
		if !inside {
			return .Permission
		}
	} else {
		return .Permission
	}

	af, aok := atomic_output_open(full, ctx.stderr_w, alloc)
	if !aok {
		return .IO_Failed
	}
	if werr := write_all_os_file(af.file, data); werr != nil {
		atomic_output_abort(&af)
		return .IO_Failed
	}
	if !atomic_output_commit(&af, ctx.stderr_w) {
		return .IO_Failed
	}
	return .None
}

@(private = "file", optimization_mode = "favor_size")
run_db_export :: proc(
	o: ^Options,
	vtable: tape.Store_IO,
	store_dir: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	out_dir := o.files[1]
	if os.exists(out_dir) && !os.is_dir(out_dir) {
		fmt.wprintf(stderr_w, "stury: db export: %q exists and is not a directory\n", out_dir)
		return EXIT_USAGE
	}
	if merr := os.make_directory_all(out_dir); merr != nil {
		fmt.wprintf(stderr_w, "stury: db export: cannot create %q: %s\n", out_dir, format_os_error(merr))
		return EXIT_USAGE
	}

	root_canon, rok := canonical_path_of(out_dir, alloc)
	if !rok {
		if aa, aerr := os.get_absolute_path(out_dir, alloc); aerr == nil {
			root_canon = aa
		} else {
			fmt.wprintf(stderr_w, "stury: db export: cannot resolve export directory %q\n", out_dir)
			return EXIT_USAGE
		}
	}
	defer delete(root_canon, alloc)

	store, code, ok_s := db_open_store(vtable, "export", stderr_w, alloc)
	if !ok_s { return code }
	defer stury.store_close(&store)

	ectx := Db_Export_Ctx {
		root_canon = strings.trim_right(root_canon, "/\\"),
		stderr_w   = stderr_w,
		alloc      = alloc,
	}
	if len(ectx.root_canon) == 0 {
		ectx.root_canon = root_canon
	}

	stats, exerr := stury.store_export(&store, {
		changed_only     = o.db_changed,
		case_insensitive = ODIN_OS == .Darwin || ODIN_OS == .Windows,
		budget           = o.budget,
		write_ctx        = &ectx,
		write_file       = db_export_write_file,
	})
	if exerr.kind != .None {
		defer stury.store_error_destroy(&exerr)
		return db_report_err(stderr_w, "export", &exerr)
	}

	sb := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	fmt.sbprintf(&sb, `"exported":%d,"skipped":%d,"bytes":%d`,
		stats.exported, stats.skipped, stats.bytes)
	strings.write_byte(&sb, '}')
	return db_emit_structured_json(o, sb.buf[:], store_dir, osink, stderr_w, alloc)
}

@(private = "file", optimization_mode = "favor_size")
run_db_index :: proc(
	o: ^Options,
	vtable: tape.Store_IO,
	store_dir: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	store, code, ok_s := db_open_store(vtable, "index", stderr_w, alloc)
	if !ok_s { return code }
	defer stury.store_close(&store)

	switch o.db_index_action {
	case .None:
		fmt.wprintln(stderr_w, "stury: db index requires an action (add, rm, ls)")
		return EXIT_USAGE
	case .Add:
		_, aerr := stury.store_index_add(&store, o.files[1], o.db_file, o.db_path, o.db_unique, o.budget)
		if aerr.kind != .None {
			defer stury.store_error_destroy(&aerr)
			return db_report_err(stderr_w, "index add", &aerr)
		}
		return EXIT_OK
	case .Rm:
		rerr := stury.store_index_rm(&store, o.files[1])
		if rerr.kind != .None {
			defer stury.store_error_destroy(&rerr)
			return db_report_err(stderr_w, "index rm", &rerr)
		}
		return EXIT_OK
	case .Ls:
		indexes, lerr := stury.store_index_ls(&store, alloc)
		if lerr.kind != .None {
			defer stury.store_error_destroy(&lerr)
			return db_report_err(stderr_w, "index ls", &lerr)
		}
		defer stury.store_destroy_index_entries(indexes, alloc)

		json_bytes, jerr := stury.store_index_ls_json(&store, indexes, alloc)
		if jerr != nil {
			fmt.wprintln(stderr_w, "stury: db index ls: out of memory")
			return EXIT_RUNTIME
		}
		defer delete(json_bytes, alloc)
		return db_emit_structured_json(o, json_bytes, store_dir, osink, stderr_w, alloc)
	}
	return EXIT_USAGE
}

@(private = "file")
Db_Query_Collect :: enum u8 {
	Stream_Json,
	Array_Wrap,
	Per_Doc,
}

@(private = "file")
Db_Query_Sink :: struct {
	osink:        ^Out_Stream,
	mode:         Db_Query_Collect,
	raw_output:   bool,
	seq_prefix:   bool,
	buf:          [dynamic]u8,
	item_ranges:  [dynamic][2]int,
	count:        u64,
	write_failed: bool,
	alloc:        runtime.Allocator,
}

@(private = "file", optimization_mode = "favor_size")
db_query_emit :: proc(ctx_raw: rawptr, json_bytes: []u8) -> bool {
	s := (^Db_Query_Sink)(ctx_raw)
	switch s.mode {
	case .Array_Wrap:
		if s.count > 0 {
			append(&s.buf, ',')
		}
		append(&s.buf, ..json_bytes)
		s.count += 1
		return true
	case .Per_Doc:
		lo := len(s.buf)
		append(&s.buf, ..json_bytes)
		hi := len(s.buf)
		append(&s.item_ranges, [2]int{lo, hi})
		s.count += 1
		return true
	case .Stream_Json:
	}
	if s.seq_prefix {
		rs := [1]u8{0x1e}
		if !out_stream_bytes(s.osink, rs[:]) {
			s.write_failed = true
			return false
		}
	}
	if s.raw_output && len(json_bytes) >= 2 && json_bytes[0] == '"' && json_bytes[len(json_bytes) - 1] == '"' {
		json_sp := engine.spec_of_id(.Json)
		if doc, berr := engine.build(json_bytes, json_sp, {}, s.alloc); berr == nil {
			defer tape.destroy_document(&doc)
			if len(doc.nodes) > 0 && doc.nodes[0].kind == .String {
				scratch: [256]u8 = ---
				str_val, owned_buf, dst := tape.decode_text(&doc, tape.ROOT, scratch[:], s.alloc)
				defer if owned_buf != nil { delete(owned_buf, s.alloc) }
				if dst == .Ok {
					if !out_stream_bytes_nl(s.osink, transmute([]u8)str_val) {
						s.write_failed = true
						return false
					}
					s.count += 1
					return true
				}
			}
		}
	}
	if !out_stream_bytes_nl(s.osink, json_bytes) {
		s.write_failed = true
		return false
	}
	s.count += 1
	return true
}

@(private = "file", optimization_mode = "favor_size")
db_query_allows_multi_doc :: proc "contextless" (o: ^Options, te: engine.Format_Entry) -> bool {
	if o.to_jcs {
		return false
	}
	#partial switch te.family {
	case .Yaml, .Cbor, .Msgpack, .Bstury:
		return true
	case .Json:
		return true
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
run_db_query :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	vtable: tape.Store_IO,
	store_dir: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	store, code, ok_s := db_open_store(vtable, "query", stderr_w, alloc)
	if !ok_s { return code }
	defer stury.store_close(&store)

	query_arg := o.files[1]
	query_src := query_arg
	query_owned := false
	if o.from_file {
		raw, owned, ok := db_read_input_bytes("query", query_arg, stdin_override, stderr_w, alloc)
		if !ok { return EXIT_USAGE }
		query_src = string(raw)
		query_owned = owned
	}
	defer if query_owned { delete(query_src, alloc) }

	to_e: engine.Format_Entry
	has_to_e := false
	if o.has_to && o.to_render == .None {
		to_e, has_to_e = engine.entry_of_spec(o.to_spec)
	}

	is_plain_json_stream := (!o.has_to && o.to_render == .None) ||
		(o.has_to && o.to_render == .None && !o.to_jcs && o.to_spec == engine.spec_of_id(.Json))
	is_tabular_target := o.to_render != .None || (has_to_e && to_e.tabular)

	mode := Db_Query_Collect.Stream_Json
	if is_tabular_target {
		mode = .Array_Wrap
	} else if !is_plain_json_stream {
		mode = .Per_Doc
	}

	is_framed_stream := is_plain_json_stream && o.has_to && (o.to_framing == .Lines || o.to_framing == .Seq)
	is_seq := is_framed_stream && o.to_framing == .Seq

	qjson := query.Json_Options{}
	if mode == .Stream_Json {
		qjson = {
			indent    = 0 if (o.compact || is_framed_stream) else int(max(o.indent, 0)),
			tab       = o.tab && !o.compact && !is_framed_stream,
			sort_keys = o.sort_keys,
			ascii     = o.ascii,
		}
	}

	sink := Db_Query_Sink {
		osink      = osink,
		mode       = mode,
		raw_output = o.raw,
		seq_prefix = is_seq,
		alloc      = alloc,
	}
	sink.buf.allocator = alloc
	sink.item_ranges.allocator = alloc
	defer delete(sink.buf)
	defer delete(sink.item_ranges)
	if mode == .Array_Wrap {
		append(&sink.buf, '[')
	}

	qopts := stury.Store_Query_Options {
		budget               = o.budget,
		file_ref             = o.db_file if o.db_file_set else "",
		compiled_globs       = o.globs[:],
		json_opts            = qjson,
		null_missing_columns = o.null_missing_columns,
	}

	qerr: stury.Store_Error
	switch {
	case o.sql:
		qerr = stury.store_query_sql(&store, query_src, db_query_emit, &sink, qopts, alloc)
	case o.sq:
		qerr = stury.store_query_sq(&store, query_src, db_query_emit, &sink, qopts, alloc)
	case:
		qerr = stury.store_query_jq(&store, query_src, db_query_emit, &sink, qopts, alloc)
	}
	if sink.write_failed {
		if qerr.kind != .None { stury.store_error_destroy(&qerr) }
		return report_stdout_error(stderr_w, osink.io_err)
	}
	if qerr.kind != .None {
		defer stury.store_error_destroy(&qerr)
		return db_report_err(stderr_w, "query", &qerr)
	}

	if mode == .Array_Wrap {
		append(&sink.buf, ']')
		return db_emit_structured_json(o, sink.buf[:], store_dir, osink, stderr_w, alloc)
	}
	if mode == .Per_Doc {
		fmt_label := "json:jcs" if o.to_jcs else (to_e.name if has_to_e else "target format")
		multi_ok := has_to_e && db_query_allows_multi_doc(o, to_e)
		if sink.count == 0 {
			if !multi_ok || (has_to_e && to_e.family == .Bstury) {
				if has_to_e && to_e.family == .Bstury {
					fmt.wprintf(stderr_w, "stury: db query: --to %s requires at least 1 output value (got 0)\n", fmt_label)
				} else {
					fmt.wprintf(stderr_w, "stury: db query: --to %s requires exactly 1 output value (got 0)\n", fmt_label)
				}
				return EXIT_RUNTIME
			}
			return db_flush_stdout(osink, stderr_w)
		}
		if sink.count == 1 {
			r0 := sink.item_ranges[0]
			return db_emit_structured_json(o, sink.buf[r0[0]:r0[1]], store_dir, osink, stderr_w, alloc)
		}
		if !multi_ok {
			fmt.wprintf(stderr_w, "stury: db query: --to %s requires a single output value (got %d)\n", fmt_label, sink.count)
			return EXIT_RUNTIME
		}
		// Multi-document output (YAML `---`, CBOR/MessagePack concatenated, JSONC/JSON5 lines, .bstury stream).
		json_sp := engine.spec_of_id(.Json)
		if to_e.family == .Bstury {
			docs := make([dynamic]tape.Document, 0, len(sink.item_ranges), alloc)
			defer {
				for &d in docs { tape.destroy_document(&d) }
				delete(docs)
			}
			for r in sink.item_ranges {
				doc, berr := engine.build(sink.buf[r[0]:r[1]], json_sp, {}, alloc)
				if berr != nil {
					_ = print_tape_error(stderr_w, store_dir, berr, sink.buf[r[0]:r[1]], json_sp)
					return EXIT_RUNTIME
				}
				append(&docs, doc)
			}
			blob, serr := engine.bstury_save_documents(docs[:], {compression = .Zstd, preserve_styles = true}, alloc)
			if serr.kind != .None {
				fmt.wprintln(stderr_w, "stury: db query: failed to encode .bstury output")
				return EXIT_RUNTIME
			}
			defer delete(blob, alloc)
			if !out_stream_bytes(osink, blob) {
				return report_stdout_error(stderr_w, osink.io_err)
			}
			return db_flush_stdout(osink, stderr_w)
		}
		wopts := make_write_opts(o, o.to_spec, o.indent)
		for r, idx in sink.item_ranges {
			item_bytes := sink.buf[r[0]:r[1]]
			doc, berr := engine.build(item_bytes, json_sp, {}, alloc)
			if berr != nil {
				_ = print_tape_error(stderr_w, store_dir, berr, item_bytes, json_sp)
				return EXIT_RUNTIME
			}
			part, _, werr := engine.write(&doc, o.to_spec, wopts, alloc)
			if werr != nil {
				code_w := report_format_error(werr, store_dir, item_bytes, json_sp, osink, stderr_w, alloc, ref_doc = &doc)
				tape.destroy_document(&doc)
				return code_w
			}
			tape.destroy_document(&doc)
			if to_e.family == .Yaml && idx > 0 {
				starts_hdr := (len(part) >= 1 && part[0] == '%') ||
					(len(part) >= 3 && part[0] == '-' && part[1] == '-' && part[2] == '-' &&
						(len(part) == 3 || part[3] == ' ' || part[3] == '\t' || part[3] == '\n' || part[3] == '\r'))
				if !starts_hdr {
					if !out_stream_bytes(osink, transmute([]u8)string("---\n")) {
						delete(part, alloc)
						return report_stdout_error(stderr_w, osink.io_err)
					}
				}
			}
			wrote := out_stream_bytes(osink, part) if to_e.binary else out_stream_bytes_nl(osink, part)
			delete(part, alloc)
			if !wrote {
				return report_stdout_error(stderr_w, osink.io_err)
			}
		}
		return db_flush_stdout(osink, stderr_w)
	}
	return db_flush_stdout(osink, stderr_w)
}

@(private = "file", optimization_mode = "favor_size")
run_db_search :: proc(
	o: ^Options,
	vtable: tape.Store_IO,
	store_dir: string,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	store, code, ok_s := db_open_store(vtable, "search", stderr_w, alloc)
	if !ok_s { return code }
	defer stury.store_close(&store)

	scope := stury.Store_Search_Scope.All
	if o.db_keys_only {
		scope = .Keys_Only
	} else if o.db_values_only {
		scope = .Values_Only
	}

	hits, serr := stury.store_search(&store, o.files[1], {
		limit          = o.db_limit,
		compiled_globs = o.globs[:],
		scope          = scope,
		budget         = o.budget,
	}, alloc)
	if serr.kind != .None {
		defer stury.store_error_destroy(&serr)
		return db_report_err(stderr_w, "search", &serr)
	}
	defer stury.store_destroy_search_hits(hits, alloc)

	json_bytes, jerr := stury.store_search_json(hits, alloc)
	if jerr != nil {
		fmt.wprintln(stderr_w, "stury: db search: out of memory")
		return EXIT_RUNTIME
	}
	defer delete(json_bytes, alloc)
	return db_emit_structured_json(o, json_bytes, store_dir, osink, stderr_w, alloc)
}
