package fuzz_cli

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:io"
import fc "fuzz:harness/common"
import "stury:cli"
import "stury:formats/json"
import "stury:lib/core/tape"

// CLI harness: Hermetic in-memory fuzzing of:
// 1. `stury serve --stdio` NDJSON RPC state machine (`serve_allow_files = false`) with protocol/security checks
// 2. `stury --stream` hand-rolled streaming JSON parser (`cli/query_stream_json*.odin`)

@(private = "file")
Cap_Writer :: struct {
	buf:       [dynamic]u8,
	max_bytes: int,
	truncated: bool,
}

@(private = "file")
cap_writer_make :: proc(cw: ^Cap_Writer) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		w := (^Cap_Writer)(data)
		#partial switch mode {
		case .Query:
			return io.query_utility({.Write, .Flush})
		case .Flush:
			return 0, .None
		case .Write:
			if w.truncated || len(w.buf) + len(p) > w.max_bytes {
				w.truncated = true
				return i64(len(p)), .None
			}
			if _, err := append(&w.buf, ..p); err != nil {
				w.truncated = true
				return 0, .Short_Write
			}
			return i64(len(p)), .None
		}
		return 0, .Empty
	}
	return io.Writer{procedure = stream_proc, data = cw}
}

@(private = "file")
validate_ndjson_lines :: proc(out: []u8, check_serve_obj, strip_rs: bool, label: string, alloc: runtime.Allocator) {
	vopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}
	rem := out
	for len(rem) > 0 {
		nl := bytes.index_byte(rem, '\n')
		line: []u8
		if nl < 0 {
			line = rem
			rem = nil
		} else {
			line = rem[:nl]
			rem = rem[nl + 1:]
		}
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		if strip_rs && len(line) > 0 && line[0] == 0x1E {
			line = line[1:]
		}
		if len(line) == 0 {
			continue
		}
		if check_serve_obj {
			doc, berr := json.build(line, .Json, vopts, alloc)
			if fc.is_syntax_err(berr) {
				fc.fuzz_abort("%s: emitted malformed JSON response line %q: %v", label, string(line), berr)
			}
			if berr == nil {
				defer tape.destroy(&doc)
				r := tape.Reader{doc = &doc}
				if root_idx, rp := tape.root(r); rp == .Found && int(root_idx) < len(doc.nodes) {
					if doc.nodes[root_idx].kind != .Object {
						fc.fuzz_abort("%s: response line is not a JSON object", label)
					}
					if ok_idx, op := tape.member(r, root_idx, "ok"); op != .Found || int(ok_idx) >= len(doc.nodes) || (doc.nodes[ok_idx].kind != .True && doc.nodes[ok_idx].kind != .False) {
						fc.fuzz_abort("%s: response object missing boolean 'ok' field", label)
					}
				}
			}
		} else {
			if verr := json.validate(line, .Json, vopts, alloc); fc.is_syntax_err(verr) {
				fc.fuzz_abort("%s: emitted malformed JSON line %q: %v", label, string(line), verr)
			}
		}
	}
}

// ---- 1. `stury serve --stdio` NDJSON RPC State Machine ----

@(export)
stury_fuzz_serve :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "serve", run_serve, allow_temp = true)
}

@(private = "file")
run_serve :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	src := fc.cursor_rest(cur)
	if len(src) == 0 || len(src) > 16384 {
		return
	}

	cw := Cap_Writer{
		buf       = make([dynamic]u8, 0, 1024, alloc),
		max_bytes = 256 * 1024,
	}
	defer delete(cw.buf)

	// Calls `serve_stdio_bytes` directly (skips per-iter CLI arg parsing; `serve_allow_files = false`).
	_ = cli.serve_stdio_bytes(src, cap_writer_make(&cw), fc.null_writer(), alloc)

	if len(cw.buf) == 0 || cw.truncated {
		return
	}
	validate_ndjson_lines(cw.buf[:], check_serve_obj = true, strip_rs = false, label = "serve", alloc = alloc)
}

// ---- 2. `stury --stream` Hand-Rolled Streaming JSON Parser (`cli/query_stream_json*.odin`) ----

@(export)
stury_fuzz_cli_stream :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "cli_stream", run_cli_stream, allow_temp = true)
}

@(private = "file")
run_cli_stream :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 2 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	if len(src) > 16384 {
		return
	}

	cw := Cap_Writer{
		buf       = make([dynamic]u8, 0, 1024, alloc),
		max_bytes = 256 * 1024,
	}
	defer delete(cw.buf)

	args_buf: [16]string
	n := 0
	args_buf[n] = "--no-config"; n += 1
	args_buf[n] = "-c"; n += 1
	args_buf[n] = "--max-depth"; n += 1; args_buf[n] = "64"; n += 1
	args_buf[n] = "--max-memory"; n += 1; args_buf[n] = "4194304"; n += 1
	if (flags & 0x01) != 0 {
		args_buf[n] = "--stream-errors"; n += 1
	} else {
		args_buf[n] = "--stream"; n += 1
	}
	if (flags & 0x02) != 0 { args_buf[n] = "--seq"; n += 1 }
	if (flags & 0x04) != 0 { args_buf[n] = "--skip-bad"; n += 1 }
	if (flags & 0x08) != 0 { args_buf[n] = "--refuse-dups"; n += 1 }
	args_buf[n] = "."; n += 1

	// `EXIT_USAGE` (2) is valid for RFC 7464 `--seq` framing errors or capped output writes.
	_ = cli.run_cli(args_buf[:n], src, cap_writer_make(&cw), fc.null_writer(), false, false, alloc)
	if len(cw.buf) == 0 || cw.truncated {
		return
	}
	validate_ndjson_lines(cw.buf[:], check_serve_obj = false, strip_rs = (flags & 0x02) != 0, label = "cli_stream", alloc = alloc)
}
