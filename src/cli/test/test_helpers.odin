package cli_tests

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "stury:cli"
import "stury:engine"

Run_Out :: struct {
	code:   int,
	stdout: string,
	stderr: string,
}

run_out_destroy :: proc(r: ^Run_Out, alloc := context.allocator) {
	delete(r.stdout, alloc)
	delete(r.stderr, alloc)
	r^ = {}
}

invoke :: proc(
	args: []string,
	stdin_bytes: Maybe([]u8) = nil,
	stdout_tty := false,
	stdin_tty := false,
	alloc := context.allocator,
	discover_config := false,
	stdin_null := false,
	config_cwd := "",
	env_config: Maybe(string) = nil,
	stderr_tty := false,
	repl_input: Maybe(string) = nil,
	force_regular_stdout := false,
) -> Run_Out {
	ob := strings.builder_make(alloc)
	eb := strings.builder_make(alloc)
	repl_override: Maybe([]u8) = nil
	if ri, ok := repl_input.?; ok {
		repl_override = transmute([]u8)ri
	}
	code := cli.run_cli(
		args,
		stdin_bytes,
		strings.to_writer(&ob),
		strings.to_writer(&eb),
		stdout_is_tty        = stdout_tty,
		stdin_is_tty         = stdin_tty,
		alloc                = alloc,
		discover_config      = discover_config,
		stdin_is_null        = stdin_null,
		config_cwd           = config_cwd,
		env_config           = env_config,
		stderr_is_tty        = stderr_tty,
		repl_input_override  = repl_override,
		force_regular_stdout = force_regular_stdout,
	)
	return {code = code, stdout = strings.to_string(ob), stderr = strings.to_string(eb)}
}

invoke_str :: proc(
	args: []string,
	stdin_text: string,
	alloc := context.allocator,
	stdout_tty := false,
	stdin_tty := false,
	stderr_tty := false,
	discover_config := false,
	config_cwd := "",
	env_config: Maybe(string) = nil,
	repl_input: Maybe(string) = nil,
	force_regular_stdout := false,
) -> Run_Out {
	return invoke(
		args,
		transmute([]u8)stdin_text,
		stdout_tty           = stdout_tty,
		stdin_tty            = stdin_tty,
		alloc                = alloc,
		discover_config      = discover_config,
		config_cwd           = config_cwd,
		env_config           = env_config,
		stderr_tty           = stderr_tty,
		repl_input           = repl_input,
		force_regular_stdout = force_regular_stdout,
	)
}

@(private = "file")
tmp_dir_seq: u64

@(private = "package")
unique_tmp_tag :: proc() -> (rv: u64, seq: u64) {
	seq = sync.atomic_add(&tmp_dir_seq, 1) + 1
	runtime.rand_bytes((^[8]u8)(&rv)[:])
	return rv, seq
}

make_tmp_dir :: proc(t: ^testing.T, alloc := context.allocator) -> string {
	base, ok := os.lookup_env("TMPDIR", alloc)
	if !ok { base, ok = os.lookup_env("TEMP", alloc) }
	if !ok { base, ok = os.lookup_env("TMP", alloc) }
	if !ok || base == "" {
		if ok { delete(base, alloc) }
		base = strings.clone("/tmp", alloc)
	}
	rv_buf: [16]u8
	seq_buf: [16]u8
	found: string
	for _ in 0 ..< 32 {
		rv, seq := unique_tmp_tag()
		name := strings.concatenate({"stury-cli-", strconv.write_uint(rv_buf[:], rv, 16), "-", strconv.write_uint(seq_buf[:], seq, 16)}, alloc)
		cand, jerr := filepath.join({base, name}, alloc)
		delete(name, alloc)
		if jerr != nil { continue }
		if os.exists(cand) {
			delete(cand, alloc)
			continue
		}
		if err := os.make_directory(cand); err == nil { found = cand; break }
		delete(cand, alloc)
	}
	delete(base, alloc)
	testing.expect(t, found != "", "could not create temporary directory")
	return found
}

drop_tmp_dir :: proc(dir: string, alloc := context.allocator) {
	_ = os.remove_all(dir)
	delete(dir, alloc)
}

join_path :: proc(t: ^testing.T, dir, name: string, alloc := context.allocator) -> string {
	p, err := filepath.join({dir, name}, alloc)
	testing.expect(t, err == nil, "filepath.join failed")
	return p
}

make_subdir :: proc(t: ^testing.T, base, rel: string, alloc := context.allocator) -> string {
	p := join_path(t, base, rel, alloc)
	err := os.make_directory_all(p)
	testing.expectf(t, err == nil, "make_directory_all %s failed: %v", p, err)
	return p
}

write_tmp_file :: proc(t: ^testing.T, dir, name: string, data: []u8, alloc := context.allocator) -> string {
	p := join_path(t, dir, name, alloc)
	err := os.write_entire_file(p, data)
	testing.expectf(t, err == nil, "write %s failed: %v", p, err)
	return p
}

write_tmp_str :: proc(t: ^testing.T, dir, name, text: string, alloc := context.allocator) -> string {
	return write_tmp_file(t, dir, name, transmute([]u8)text, alloc)
}

@(private = "package")
pipe_stdin_lock: sync.Mutex

// Serializes tests touching process-wide signal handlers (`SIGINT`/`SIGTERM`/`SIGPIPE`) or stop flags.
@(private = "package")
stop_signal_test_lock: sync.Mutex

// Feeds `input` through a real anonymous OS pipe into `os.stdin` on a background thread
// so large payloads never deadlock and unread bytes are drained before joining.
invoke_pipe_stdin :: proc(
	t: ^testing.T,
	args: []string,
	input: []u8,
	chunk_size := 64 * 1024,
	first_chunk_size := 0,
	chunk_delay: time.Duration = 0,
) -> Run_Out {
	Pipe_Feed :: struct {
		w:                ^os.File,
		data:             []u8,
		chunk_size:       int,
		first_chunk_size: int,
		chunk_delay:      time.Duration,
	}
	feed_proc :: proc(th: ^thread.Thread) {
		pf := (^Pipe_Feed)(th.data)
		cs := pf.chunk_size if pf.chunk_size > 0 else 64 * 1024
		off := 0
		if pf.first_chunk_size > 0 && len(pf.data) > 0 {
			end := min(pf.first_chunk_size, len(pf.data))
			n, werr := os.write(pf.w, pf.data[0:end])
			if werr != nil || n <= 0 {
				_ = os.close(pf.w)
				return
			}
			off = n
			if pf.chunk_delay > 0 && off < len(pf.data) {
				time.sleep(pf.chunk_delay)
			}
		}
		for off < len(pf.data) {
			end := min(off + cs, len(pf.data))
			n, werr := os.write(pf.w, pf.data[off:end])
			if werr != nil || n <= 0 { break }
			off += n
			if pf.chunk_delay > 0 && off < len(pf.data) {
				time.sleep(pf.chunk_delay)
			}
		}
		_ = os.close(pf.w)
	}

	sync.mutex_guard(&pipe_stdin_lock)
	r, w, perr := os.pipe()
	testing.expectf(t, perr == nil && r != nil && w != nil, "os.pipe failed: %v", perr)
	if perr != nil || r == nil || w == nil {
		return {}
	}
	pf := Pipe_Feed{
		w                = w,
		data             = input,
		chunk_size       = chunk_size,
		first_chunk_size = first_chunk_size,
		chunk_delay      = chunk_delay,
	}
	th := thread.create(feed_proc)
	th.data = &pf
	thread.start(th)

	prev_stdin := os.stdin
	os.stdin = r
	res := invoke(args)
	os.stdin = prev_stdin

	drain_buf: [8192]u8
	for {
		n, derr := os.read(r, drain_buf[:])
		if derr != nil || n <= 0 { break }
	}
	_ = os.close(r)
	thread.join(th)
	thread.destroy(th)
	return res
}

compress_test_bytes :: proc(t: ^testing.T, kind: engine.Compression_Kind, raw: []u8, alloc := context.allocator) -> []u8 {
	out, err := engine.compress_bytes(kind, raw, allocator = alloc)
	testing.expectf(t, err == .None, "compress_bytes(%v) failed: %v", kind, err)
	return out
}

columnar_readback :: proc(t: ^testing.T, dir: string, to: string, blob: []u8, alloc := context.allocator) -> string {
	name := "shape.parquet" if to == "parquet" else "shape.arrow"
	f := write_tmp_file(t, dir, name, blob, alloc)
	defer delete(f, alloc)
	r := invoke({"--from", to, "-c", ".", f}, alloc = alloc)
	defer run_out_destroy(&r, alloc)
	testing.expectf(t, r.code == 0, "readback %s failed: %s", to, r.stderr)
	return strings.clone(r.stdout, alloc)
}

// Builds a deeply nested JSON document such as `[[[...1...]]]` or `{"a":{"a":...}}`.
make_deep_json :: proc(depth: int, open_tok := "[", close_tok := "]", inner := "1", alloc := context.allocator) -> string {
	sb := strings.builder_make(0, depth * (len(open_tok) + len(close_tok)) + len(inner), alloc)
	for _ in 0 ..< depth { strings.write_string(&sb, open_tok) }
	strings.write_string(&sb, inner)
	for _ in 0 ..< depth { strings.write_string(&sb, close_tok) }
	return strings.to_string(sb)
}

// Extracts the string value of `"key":"..."` (or custom JSON string key prefix) from a JSON line.
extract_json_key_str :: proc(line: string, prefix := `"key":"`, alloc := context.allocator) -> string {
	idx := strings.index(line, prefix)
	if idx < 0 { return "" }
	rest := line[idx + len(prefix):]
	end := strings.index_byte(rest, '"')
	if end < 0 { return "" }
	return strings.clone(rest[:end], alloc)
}

// Runs `args`, asserts exit code and optional exact/substring output checks, then frees buffers.
expect_cli :: proc(
	t: ^testing.T,
	args: []string,
	stdin_text: Maybe(string) = nil,
	want_code := 0,
	want_stdout: Maybe(string) = nil,
	stdout_contains := "",
	stderr_contains := "",
	stderr_not_contains := "",
	stdout_tty := false,
	stdin_tty := false,
	stderr_tty := false,
	discover_config := false,
	config_cwd := "",
	env_config: Maybe(string) = nil,
	repl_input: Maybe(string) = nil,
	force_regular_stdout := false,
	loc := #caller_location,
) {
	in_bytes: Maybe([]u8) = nil
	if st, ok := stdin_text.?; ok {
		in_bytes = transmute([]u8)st
	}
	r := invoke(
		args,
		in_bytes,
		stdout_tty           = stdout_tty,
		stdin_tty            = stdin_tty,
		discover_config      = discover_config,
		config_cwd           = config_cwd,
		env_config           = env_config,
		stderr_tty           = stderr_tty,
		repl_input           = repl_input,
		force_regular_stdout = force_regular_stdout,
	)
	defer run_out_destroy(&r)
	testing.expectf(t, r.code == want_code, "args=%v code=%d want=%d stdout=%q stderr=%q", args, r.code, want_code, r.stdout, r.stderr, loc = loc)
	if ws, ok := want_stdout.?; ok {
		testing.expectf(t, r.stdout == ws, "args=%v stdout=%q want=%q stderr=%q", args, r.stdout, ws, r.stderr, loc = loc)
	}
	if stdout_contains != "" {
		testing.expectf(t, strings.contains(r.stdout, stdout_contains), "args=%v stdout=%q missing=%q", args, r.stdout, stdout_contains, loc = loc)
	}
	if stderr_contains != "" {
		testing.expectf(t, strings.contains(r.stderr, stderr_contains), "args=%v stderr=%q missing=%q", args, r.stderr, stderr_contains, loc = loc)
	}
	if stderr_not_contains != "" {
		testing.expectf(t, !strings.contains(r.stderr, stderr_not_contains), "args=%v stderr=%q unexpectedly contains %q", args, r.stderr, stderr_not_contains, loc = loc)
	}
}

@(private = "file")
build_threaded_args :: proc(args: []string, tail_args: []string, th: string, alloc := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, len(args) + len(tail_args) + 2, alloc)
	has_sub := len(args) > 0 && (args[0] == "check" || args[0] == "fmt" || args[0] == "edit" || args[0] == "diff" || args[0] == "schema" || args[0] == "inspect")
	if has_sub {
		append(&out, args[0], "--threads", th)
		append(&out, ..args[1:])
	} else {
		append(&out, "--threads", th)
		append(&out, ..args)
	}
	if len(tail_args) > 0 {
		append(&out, ..tail_args)
	}
	return out
}

// Runs `args` (+ optional `tail_args`) with `--threads 1` and each thread count in `threads`,
// verifying exact byte-for-byte parity of exit code, stdout, and stderr.
// Returns the `--threads 1` result (caller owns and must `run_out_destroy(&r)`).
expect_parallel_parity :: proc(
	t: ^testing.T,
	args: []string,
	tail_args: []string = nil,
	threads: []string = {"4"},
	stdin_bytes: Maybe([]u8) = nil,
	discover_config := false,
	config_cwd := "",
	want_code := -1,
	loc := #caller_location,
) -> Run_Out {
	a1 := build_threaded_args(args, tail_args, "1")
	defer delete(a1)
	r1 := invoke(a1[:], stdin_bytes, discover_config = discover_config, config_cwd = config_cwd)
	if want_code >= 0 {
		testing.expectf(t, r1.code == want_code, "args=%v --threads 1 code=%d want=%d stderr=%q", args, r1.code, want_code, r1.stderr, loc = loc)
	}
	for th in threads {
		ap := build_threaded_args(args, tail_args, th)
		rp := invoke(ap[:], stdin_bytes, discover_config = discover_config, config_cwd = config_cwd)
		delete(ap)
		testing.expectf(t, rp.code == r1.code, "args=%v --threads %s code=%d want=%d", args, th, rp.code, r1.code, loc = loc)
		testing.expectf(t, rp.stdout == r1.stdout, "args=%v --threads %s stdout mismatch (len %d vs %d)", args, th, len(rp.stdout), len(r1.stdout), loc = loc)
		testing.expectf(t, rp.stderr == r1.stderr, "args=%v --threads %s stderr mismatch (%q vs %q)", args, th, rp.stderr, r1.stderr, loc = loc)
		run_out_destroy(&rp)
	}
	return r1
}
