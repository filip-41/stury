package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"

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
	in_comp := engine.Compression_Kind.None,
	in_enc := engine.Encoding.Auto,
	in_had_bom := false,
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
		out_comp := compress_mode_to_kind(o.compress)
		if o.compress == .Auto && (in_comp == .Gzip || in_comp == .Zstd || in_comp == .Lz4) {
			out_comp = in_comp
		}
		if in_comp != .None && out_comp == .None && o.decompress != .None {
			fmt.wprintf(stderr_w, "stury: error: %s: refusing to overwrite compressed (%s) file with uncompressed output\n", path, engine.compression_name(in_comp))
			return EXIT_RUNTIME
		}
		need_write := !bytes.equal(data, orig) || (o.compress != .None && o.compress != .Auto && out_comp != in_comp)
		if need_write {
			payload := data
			enc_buf: []u8
			if !is_binary && in_enc != .Auto && (in_enc != .Utf_8 || in_had_bom) {
				eb, eerr := engine.transcode_from_utf8(data, in_enc, in_had_bom, alloc)
				if eerr.kind != .None {
					fmt.wprintf(stderr_w, "stury: error: %s: output cannot be encoded as %s\n", path, engine.encoding_name(in_enc))
					return EXIT_RUNTIME
				}
				enc_buf = eb
				payload = enc_buf
			}
			defer delete(enc_buf, alloc)
			write_data := payload
			comp_buf: []u8
			if out_comp != .None {
				cb, cerr := engine.compress_bytes(out_comp, payload, compress_opts_of(o, out_comp), alloc)
				if cerr != .None {
					fmt.wprintf(stderr_w, "stury: error: Could not compress %s (%s)\n", path, engine.compression_name(out_comp))
					return EXIT_RUNTIME
				}
				comp_buf = cb
				write_data = comp_buf
			}
			defer delete(comp_buf, alloc)
			if err := atomic_write_file(path, write_data, alloc); err != nil {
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
	no_snippet := false,
	ref_doc: ^tape.Document = nil,
	ref_root := tape.ROOT,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
) -> int {
	switch err in ferr {
	case tape.Error:
		if ci_rep != nil {
			_ = ci_record_tape_error(ci_rep, display, err, src, sp, place_src, place_off, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset)
			return EXIT_RUNTIME
		}
		return print_tape_error(stderr_w, display, err, src, sp, false, place_src, place_off, no_snippet = no_snippet, line_offset = line_offset, col_offset = col_offset)
	case engine.Write_Error:
		if ioe, is_io := err.(io.Error); is_io {
			osink.failed, osink.io_err = true, ioe
			return EXIT_USAGE
		}
		msg: string
		if _, is_ref := err.(engine.Write_Refused); is_ref {
			if ref_doc != nil {
				msg = write_error_string_ctx(err, ref_doc, to_sp, alloc, ref_root)
			} else if sp != nil && len(src) > 0 {
				if doc, berr := engine.build(src, sp, ro, alloc); berr == nil {
					defer tape.destroy_document(&doc)
					msg = write_error_string_ctx(err, &doc, to_sp, alloc)
				}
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

// ---- Multi-file parallel wave helpers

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
