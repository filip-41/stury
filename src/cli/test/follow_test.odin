package cli_tests

import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "stury:cli"
import "stury:testkit"

// Fixed-capacity synchronized byte sink so the test's main thread runs `cli.run_cli` under the per-test
// tracking allocator while the driver thread observes live flushed output with zero cross-thread allocations.
@(private = "file")
Follow_Sync_Buf :: struct {
	mu:   sync.Mutex,
	cond: sync.Cond,
	data: [32768]u8,
	n:    int,
}

@(private = "file")
follow_sync_writer :: proc(sb: ^Follow_Sync_Buf) -> io.Writer {
	return io.Writer{data = sb, procedure = proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
		_ = offset
		_ = whence
		buf := (^Follow_Sync_Buf)(stream_data)
		#partial switch mode {
		case .Write:
			sync.mutex_lock(&buf.mu)
			avail := len(buf.data) - buf.n
			take := min(len(p), avail)
			if take > 0 {
				copy(buf.data[buf.n:buf.n + take], p[:take])
				buf.n += take
			}
			sync.cond_broadcast(&buf.cond)
			sync.mutex_unlock(&buf.mu)
			return i64(len(p)), .None
		case .Flush:
			return 0, .None
		case .Query:
			return io.query_utility({.Write, .Flush})
		}
		return 0, .Empty
	}}
}

@(private = "file")
sync_buf_wait_contains :: proc(sb: ^Follow_Sync_Buf, needle: string, timeout_ms: i64 = 4000) -> bool {
	deadline := time.tick_now()
	limit := time.Duration(timeout_ms) * time.Millisecond
	sync.mutex_lock(&sb.mu)
	defer sync.mutex_unlock(&sb.mu)
	for {
		cur := string(sb.data[:sb.n])
		if strings.contains(cur, needle) {
			return true
		}
		elapsed := time.tick_since(deadline)
		if elapsed >= limit {
			return false
		}
		rem := limit - elapsed
		_ = sync.cond_wait_with_timeout(&sb.cond, &sb.mu, min(rem, 50 * time.Millisecond))
	}
}

@(private = "file")
sync_buf_len :: proc(sb: ^Follow_Sync_Buf) -> int {
	sync.mutex_lock(&sb.mu)
	defer sync.mutex_unlock(&sb.mu)
	return sb.n
}

@(private = "file")
sync_buf_expect_quiet :: proc(sb: ^Follow_Sync_Buf, prev_len: int, wait_ms: i64 = 90) -> bool {
	deadline := time.tick_now()
	limit := time.Duration(wait_ms) * time.Millisecond
	sync.mutex_lock(&sb.mu)
	defer sync.mutex_unlock(&sb.mu)
	for {
		if sb.n != prev_len {
			return false
		}
		elapsed := time.tick_since(deadline)
		if elapsed >= limit {
			return true
		}
		_ = sync.cond_wait_with_timeout(&sb.cond, &sb.mu, limit - elapsed)
	}
}

@(private = "file")
sync_buf_string :: proc(sb: ^Follow_Sync_Buf) -> string {
	n := sync_buf_len(sb)
	return string(sb.data[:n])
}

@(private = "file")
append_bytes :: proc(path: string, data: []u8) -> bool {
	f, err := os.open(path, {.Write, .Append, .Create})
	if err != nil {
		return false
	}
	defer os.close(f)
	for left := data; len(left) > 0; {
		n, werr := os.write(f, left)
		if werr != nil || n <= 0 {
			return false
		}
		left = left[n:]
	}
	return true
}

@(private = "file")
truncate_bytes :: proc(path: string, data: []u8) -> bool {
	f, err := os.open(path, {.Write, .Trunc, .Create})
	if err != nil {
		return false
	}
	defer os.close(f)
	for left := data; len(left) > 0; {
		n, werr := os.write(f, left)
		if werr != nil || n <= 0 {
			return false
		}
		left = left[n:]
	}
	return true
}

@(private = "file")
Follow_Step_Kind :: enum {
	Wait_Out,
	Wait_Err,
	Append,
	Truncate,
	Expect_Quiet,
	Sleep_Ms,
}

@(private = "file")
Follow_Step :: struct {
	kind: Follow_Step_Kind,
	text: string,
	raw:  []u8,
	ms:   i64,
}

@(private = "file")
Follow_Driver_Ctx :: struct {
	path:   string,
	aux:    string,
	out:    ^Follow_Sync_Buf,
	err:    ^Follow_Sync_Buf,
	action: proc(ctx: ^Follow_Driver_Ctx),
	steps:  []Follow_Step,
	fail:   [256]u8,
	fail_n: int,
}

@(private = "file")
driver_fail :: proc(ctx: ^Follow_Driver_Ctx, msg: string) {
	if ctx.fail_n == 0 {
		take := min(len(msg), len(ctx.fail))
		copy(ctx.fail[:take], msg[:take])
		ctx.fail_n = take
	}
	cli.follow_request_stop()
}

@(private = "file")
run_follow_live :: proc(
	t: ^testing.T,
	args: []string,
	path: string,
	action: proc(ctx: ^Follow_Driver_Ctx),
	aux := "",
	steps: []Follow_Step = nil,
	alloc := context.allocator,
) -> (code: int, stdout: string, stderr: string) {
	sync.mutex_guard(&stop_signal_test_lock)
	cli.follow_reset_stop()
	defer cli.follow_reset_stop()

	out_buf := new(Follow_Sync_Buf, alloc)
	err_buf := new(Follow_Sync_Buf, alloc)
	defer {
		free(out_buf, alloc)
		free(err_buf, alloc)
	}

	ctx := Follow_Driver_Ctx{
		path   = path,
		aux    = aux,
		out    = out_buf,
		err    = err_buf,
		action = action,
		steps  = steps,
	}

	driver := thread.create(proc(th: ^thread.Thread) {
		c := (^Follow_Driver_Ctx)(th.data)
		c.action(c)
	})
	testing.expect(t, driver != nil, "failed to create follow driver thread")
	if driver == nil {
		return -1, "", ""
	}
	driver.data = &ctx
	thread.start(driver)

	code = cli.run_cli(args, nil, follow_sync_writer(out_buf), follow_sync_writer(err_buf), false, false, alloc)

	// Ensure driver wakes up and finishes even if `cli.run_cli` exited early (e.g. `halt` or error).
	cli.follow_request_stop()
	thread.destroy(driver)

	if ctx.fail_n > 0 {
		testing.expectf(t, false, "follow driver failed: %s (stdout=%q stderr=%q)", string(ctx.fail[:ctx.fail_n]), sync_buf_string(out_buf), sync_buf_string(err_buf))
	}
	return code, strings.clone(sync_buf_string(out_buf), alloc), strings.clone(sync_buf_string(err_buf), alloc)
}

@(private = "file")
run_follow_script :: proc(
	t: ^testing.T,
	args: []string,
	path: string,
	steps: []Follow_Step,
	alloc := context.allocator,
) -> (code: int, stdout: string, stderr: string) {
	return run_follow_live(t, args, path, proc(c: ^Follow_Driver_Ctx) {
		for s in c.steps {
			data := s.raw if len(s.raw) > 0 else transmute([]u8)s.text
			switch s.kind {
			case .Wait_Out:
				if !sync_buf_wait_contains(c.out, s.text) { driver_fail(c, s.text); return }
			case .Wait_Err:
				if !sync_buf_wait_contains(c.err, s.text) { driver_fail(c, s.text); return }
			case .Append:
				if !append_bytes(c.path, data) { driver_fail(c, "append failed"); return }
			case .Truncate:
				if !truncate_bytes(c.path, data) { driver_fail(c, "truncate failed"); return }
			case .Expect_Quiet:
				before := sync_buf_len(c.out)
				if len(data) > 0 && !append_bytes(c.path, data) { driver_fail(c, "append quiet failed"); return }
				if !sync_buf_expect_quiet(c.out, before) { driver_fail(c, "emitted on incomplete input"); return }
			case .Sleep_Ms:
				time.sleep(time.Duration(s.ms) * time.Millisecond)
			}
		}
		cli.follow_request_stop()
	}, steps = steps, alloc = alloc)
}

@(test)
follow_refuses_invalid_options_and_formats :: proc(t: ^testing.T) {
	testkit.deadline(t)
	sync.mutex_guard(&stop_signal_test_lock)
	cli.follow_reset_stop()
	defer cli.follow_reset_stop()
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	jpath := write_tmp_file(t, dir, "a.ndjson", transmute([]u8)string("{\"a\":1}\n")); defer delete(jpath)
	gzpath := write_tmp_file(t, dir, "a.ndjson.gz", transmute([]u8)string("")); defer delete(gzpath)
	tomlpath := write_tmp_file(t, dir, "a.toml", transmute([]u8)string("a = 1\n")); defer delete(tomlpath)
	xmlpath := write_tmp_file(t, dir, "a.xml", transmute([]u8)string("<a/>")); defer delete(xmlpath)
	htmlpath := write_tmp_file(t, dir, "a.html", transmute([]u8)string("<p>x</p>")); defer delete(htmlpath)
	missing := join_path(t, dir, "missing.ndjson"); defer delete(missing)

	{
		rh := invoke({"--help"}); defer run_out_destroy(&rh)
		testing.expect_value(t, rh.code, 0)
		testing.expect(t, strings.contains(rh.stdout, "--follow"), rh.stdout)
	}

	Refusal :: struct {
		args: []string,
		want: string,
	}
	cases := []Refusal{
		{{"--follow", "."}, "--follow follows named files, directories, or globs, and none was given"},
		{{"--follow", ".", "-"}, "not stdin"},
		{{"--follow", ".", gzpath}, "cannot follow a compressed file"},
		{{"--follow", "-s", ".", jpath}, "cannot be combined with --slurp"},
		{{"--follow", "-n", ".", jpath}, "cannot be combined with --null-input"},
		{{"--follow", "--each", ".", jpath}, "cannot be combined with --each"},
		{{"--follow", "--stream", ".", jpath}, "cannot be combined with --stream"},
		{{"--follow", "--stream", "--stream-errors", ".", jpath}, "cannot be combined with --stream"},
		{{"--follow", "--to", "table", ".", jpath}, "cannot be combined with --to table"},
		{{"--follow", "--to", "markdown", ".", jpath}, "cannot be combined with --to markdown"},
		{{"--follow", "--to", "csv", "--grow-header", ".", jpath}, "cannot be combined with --grow-header"},
		{{"--follow", "--files-from", jpath, ".", jpath}, "cannot be combined with --files-from"},
		{{"check", "--follow", jpath}, "cannot be combined with check"},
		{{"fmt", "--follow", jpath}, "cannot be combined with fmt"},
		{{"edit", "--follow", ".a=1", jpath}, "cannot be combined with edit"},
		{{"diff", "--follow", jpath, jpath}, "cannot be combined with diff"},
		{{"inspect", "--follow", jpath}, "cannot be combined with inspect"},
		{{"schema", "infer", "--follow", jpath}, "cannot be combined with schema"},
		{{"--follow", "--from", "json5", ".", jpath}, "--follow reads records"},
		{{"--follow", "--from", "jsonc", ".", jpath}, "--follow reads records"},
		{{"--follow", "--from", "toml", ".", jpath}, "--follow reads records"},
		{{"--follow", "--from", "xml", ".", jpath}, "--follow reads records"},
		{{"--follow", "--from", "html", ".", jpath}, "--follow reads records"},
		{{"--follow", ".", tomlpath}, "--follow reads records"},
		{{"--follow", ".", xmlpath}, "--follow reads records"},
		{{"--follow", ".", htmlpath}, "--follow reads records"},
		{{"--follow", ".", missing}, "Could not open"},
	}

	for tc in cases {
		r := invoke(tc.args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2, "args=%v: expected exit 2, got %d (stderr=%q)", tc.args, r.code, r.stderr)
		testing.expectf(t, strings.contains(r.stderr, tc.want), "args=%v: expected %q in stderr %q", tc.args, tc.want, r.stderr)
	}
}

@(test)
follow_ndjson_partial_bad_quarantine_and_truncation :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Clean NDJSON run (partial write held -> completed -> truncated -> clean stop => exit 0).
	clean_path := write_tmp_str(t, dir, "clean.ndjson", "{\"a\":1}\n"); defer delete(clean_path)
	code, out, err := run_follow_script(t, {"--follow", "-c", "--from", "ndjson", ".a", clean_path}, clean_path, {
		{.Wait_Out, "1\n", nil, 0},
		{.Expect_Quiet, "{\"a\":", nil, 0},
		{.Append, "2}\n", nil, 0},
		{.Wait_Out, "1\n2\n", nil, 0},
		{.Truncate, "{\"a\":3}\n", nil, 0},
		{.Wait_Err, "file truncated\n", nil, 0},
		{.Wait_Out, "1\n2\n3\n", nil, 0},
	})
	defer { delete(out); delete(err) }
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out, "1\n2\n3\n")
	testing.expect(t, strings.contains(err, "file truncated\n"), err)

	// 2. Bad record skipped automatically + written to `--quarantine`, partial write still held, continues tailing.
	bad_path := write_tmp_str(t, dir, "bad.ndjson", "{\"a\":1}\n"); defer delete(bad_path)
	q_path := join_path(t, dir, "quarantine.jsonl"); defer delete(q_path)
	bcode, bout, berr := run_follow_script(t, {"--follow", "-c", "--from", "ndjson", "--quarantine", q_path, ".a", bad_path}, bad_path, {
		{.Wait_Out, "1\n", nil, 0},
		{.Append, "{bad}\n", nil, 0},
		{.Wait_Err, "ignoring parse error:", nil, 0},
		{.Expect_Quiet, "{\"a\":", nil, 0},
		{.Append, "2}\n", nil, 0},
		{.Wait_Out, "1\n2\n", nil, 0},
	})
	defer { delete(bout); delete(berr) }
	testing.expect_value(t, bcode, 5)
	testing.expect_value(t, bout, "1\n2\n")
	expected_loc := fmt.aprintf("%s:2:2:", bad_path); defer delete(expected_loc)
	testing.expect(t, strings.contains(berr, expected_loc), berr)
	testing.expect(t, strings.contains(berr, "1 bad record skipped\n"), berr)

	qbytes, qerr := os.read_entire_file(q_path, context.allocator)
	testing.expectf(t, qerr == nil, "read quarantine failed: %v", qerr)
	defer delete(qbytes)
	qtext := string(qbytes)
	expected_qloc, qalloc := strings.replace_all(expected_loc[:len(expected_loc) - 1], `\`, `\\`)
	defer if qalloc { delete(expected_qloc) }
	testing.expect(t, strings.contains(qtext, expected_qloc) && strings.contains(qtext, "{bad}"), qtext)
}

@(test)
follow_concatenated_json_and_raw_input :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Concatenated JSON texts (multi-line object split across writes, then truncated with two objects on one line).
	jpath := write_tmp_str(t, dir, "texts.json", "{\"a\":1}\n"); defer delete(jpath)
	code, out, err := run_follow_script(t, {"--follow", "-c", ".a", jpath}, jpath, {
		{.Wait_Out, "1\n", nil, 0},
		{.Expect_Quiet, "{\"a\":\n", nil, 0},
		{.Append, "2}\n", nil, 0},
		{.Wait_Out, "1\n2\n", nil, 0},
		{.Truncate, "{\"a\":3} {\"a\":4}\n", nil, 0},
		{.Wait_Err, "file truncated\n", nil, 0},
		{.Wait_Out, "1\n2\n3\n4\n", nil, 0},
	})
	defer { delete(out); delete(err) }
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out, "1\n2\n3\n4\n")
	testing.expect(t, strings.contains(err, "file truncated\n"), err)

	// 2. Raw input (`-R`) with partial line held, truncation, and trailing line without newline drained on stop.
	rpath := write_tmp_str(t, dir, "raw.txt", "one\n"); defer delete(rpath)
	rcode, rout, rerr := run_follow_script(t, {"--follow", "-R", ".", rpath}, rpath, {
		{.Wait_Out, "\"one\"\n", nil, 0},
		{.Expect_Quiet, "tw", nil, 0},
		{.Append, "o\n", nil, 0},
		{.Wait_Out, "\"one\"\n\"two\"\n", nil, 0},
		{.Truncate, "three\n", nil, 0},
		{.Wait_Err, "file truncated\n", nil, 0},
		{.Wait_Out, "\"three\"\n", nil, 0},
		{.Append, "four", nil, 0},
		{.Sleep_Ms, "", nil, 60},
	})
	defer { delete(rout); delete(rerr) }
	testing.expect_value(t, rcode, 0)
	testing.expect_value(t, rout, "\"one\"\n\"two\"\n\"three\"\n\"four\"\n")
	testing.expect(t, strings.contains(rerr, "file truncated\n"), rerr)
}

@(test)
follow_seq_rfc7464_and_final_drain_on_stop :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	spath := write_tmp_str(t, dir, "stream.seq", "\x1e{\"a\":1}\n\x1e{\"a\":2}\n"); defer delete(spath)
	code, out, err := run_follow_script(t, {"--follow", "-c", "--seq", ".a", spath}, spath, {
		{.Wait_Out, "\x1e1\n", nil, 0},
		{.Expect_Quiet, "", nil, 0},
		{.Append, "\x1e{\"a\":3}\n", nil, 0},
		{.Wait_Out, "\x1e1\n\x1e2\n", nil, 0},
		{.Truncate, "\x1e{\"a\":5}\n", nil, 0},
		{.Wait_Err, "file truncated\n", nil, 0},
		{.Append, "\x1e{\"a\":6}\n", nil, 0},
		{.Wait_Out, "\x1e1\n\x1e2\n\x1e5\n", nil, 0},
	})
	defer { delete(out); delete(err) }
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out, "\x1e1\n\x1e2\n\x1e5\n\x1e6\n")
	testing.expect(t, strings.contains(err, "file truncated\n"), err)
}

@(test)
follow_csv_header_multiline_comments_and_dups :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. CSV header retention, partial row held, quoted multiline cell held, and new header on truncation.
	cpath := write_tmp_str(t, dir, "rows.csv", "k,v\na,1\n"); defer delete(cpath)
	code, out, err := run_follow_script(t, {"--follow", "-c", "--from", "csv", ".", cpath}, cpath, {
		{.Wait_Out, "{\"k\":\"a\",\"v\":\"1\"}\n", nil, 0},
		{.Expect_Quiet, "b,\"x\n", nil, 0},
		{.Append, "y\"\n", nil, 0},
		{.Wait_Out, "{\"k\":\"b\",\"v\":\"x\\ny\"}\n", nil, 0},
		{.Truncate, "x,y\nc,3\n", nil, 0},
		{.Wait_Err, "file truncated\n", nil, 0},
		{.Wait_Out, "{\"x\":\"c\",\"y\":\"3\"}\n", nil, 0},
	})
	defer { delete(out); delete(err) }
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out, "{\"k\":\"a\",\"v\":\"1\"}\n{\"k\":\"b\",\"v\":\"x\\ny\"}\n{\"x\":\"c\",\"y\":\"3\"}\n")
	testing.expect(t, strings.contains(err, "file truncated\n"), err)

	// 2. CSV `--comment '#'` with `.@comment` across partial writes and truncation.
	cmpath := write_tmp_str(t, dir, "notes.csv", "# t\nk,v\n#a\na,1\n"); defer delete(cmpath)
	ccode, cout, cerr := run_follow_script(t, {"--follow", "-c", "--from", "csv", "--comment", "#", ".@comment", cmpath}, cmpath, {
		{.Wait_Out, "[\"a\"]\n", nil, 0},
		{.Expect_Quiet, "#b\nb,", nil, 0},
		{.Append, "2\n", nil, 0},
		{.Wait_Out, "[\"a\"]\n[\"b\"]\n", nil, 0},
		{.Truncate, "k,v\n#c\nc,3\n", nil, 0},
		{.Wait_Err, "file truncated\n", nil, 0},
		{.Wait_Out, "[\"a\"]\n[\"b\"]\n[\"c\"]\n", nil, 0},
	})
	defer { delete(cout); delete(cerr) }
	testing.expect_value(t, ccode, 0)
	testing.expect_value(t, cout, "[\"a\"]\n[\"b\"]\n[\"c\"]\n")

	// 3. CSV with `--dups last` (split header) and `--dups first`.
	dpath := write_tmp_str(t, dir, "dups.csv", "a,a"); defer delete(dpath)
	dcode, dout, derr := run_follow_script(t, {"--follow", "-c", "--from", "csv", "--dups", "last", ".", dpath}, dpath, {
		{.Sleep_Ms, "", nil, 60},
		{.Append, "\n", nil, 0},
		{.Sleep_Ms, "", nil, 60},
		{.Append, "1,2\n", nil, 0},
		{.Wait_Out, "{\"a\":\"2\"}\n", nil, 0},
		{.Append, "3,4\n", nil, 0},
		{.Wait_Out, "{\"a\":\"4\"}\n", nil, 0},
	})
	defer { delete(dout); delete(derr) }
	testing.expect_value(t, dcode, 0)
	testing.expect_value(t, dout, "{\"a\":\"2\"}\n{\"a\":\"4\"}\n")

	fpath := write_tmp_str(t, dir, "dups_first.csv", "a,a\n1,2\n"); defer delete(fpath)
	fcode, fout, ferr := run_follow_script(t, {"--follow", "-c", "--from", "csv", "--dups", "first", ".", fpath}, fpath, {
		{.Wait_Out, "{\"a\":\"1\"}\n", nil, 0},
	})
	defer { delete(fout); delete(ferr) }
	testing.expect_value(t, fcode, 0)
	testing.expect_value(t, fout, "{\"a\":\"1\"}\n")

	cfg := write_tmp_str(t, dir, "stury.toml", "version = 1\n[[rules]]\nfiles = [\"semi.csv\"]\ndelimiter = \";\"\n"); defer delete(cfg)
	scpath := write_tmp_str(t, dir, "semi.csv", "k;v\na;1\n"); defer delete(scpath)
	scode, sout, serr := run_follow_script(t, {"--config", cfg, "--follow", "-c", ".v", scpath}, scpath, {
		{.Wait_Out, "\"1\"\n", nil, 0},
	})
	defer { delete(sout); delete(serr) }
	testing.expect_value(t, scode, 0)
	testing.expect_value(t, sout, "\"1\"\n")
}

@(test)
follow_binary_cbor_msgpack_and_yaml :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1-2. CBOR & MessagePack sequences (0x0a inside item is not a newline; split item held; truncated).
	Bin_Case :: struct {
		from, fname: string,
		init, p1, p2, trunc: []u8,
	}
	for bc in ([?]Bin_Case{
		{"cbor",    "items.cbor",    {0x82, 0x0a, 0x01}, {0xa1, 0x61}, {0x61, 0x0a}, {0x83, 0x01, 0x0a, 0x02}},
		{"msgpack", "items.msgpack", {0x92, 0x0a, 0x01}, {0x81, 0xa1}, {0x61, 0x0a}, {0x93, 0x01, 0x0a, 0x02}},
	}) {
		bp := write_tmp_file(t, dir, bc.fname, bc.init); defer delete(bp)
		code, out, err := run_follow_script(t, {"--follow", "-c", "--from", bc.from, ".", bp}, bp, {
			{.Wait_Out, "[10,1]\n", nil, 0},
			{.Expect_Quiet, "", bc.p1, 0},
			{.Append, "", bc.p2, 0},
			{.Wait_Out, "{\"a\":10}\n", nil, 0},
			{.Truncate, "", bc.trunc, 0},
			{.Wait_Err, "file truncated\n", nil, 0},
			{.Wait_Out, "[1,10,2]\n", nil, 0},
		})
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, "[10,1]\n{\"a\":10}\n[1,10,2]\n")
	}

	// 3. YAML multi-document stream (doc 1 emitted once `---` starts doc 2; final doc emitted on stop).
	ypath := write_tmp_str(t, dir, "docs.yaml", "---\na: 1\n---\na:"); defer delete(ypath)
	ycode, yout, yerr := run_follow_script(t, {"--follow", "-c", "--from", "yaml", ".a", ypath}, ypath, {
		{.Wait_Out, "1\n", nil, 0},
		{.Expect_Quiet, "", nil, 0},
		{.Append, " 2\n---\na: 3\n", nil, 0},
		{.Wait_Out, "1\n2\n", nil, 0},
	})
	defer { delete(yout); delete(yerr) }
	testing.expect_value(t, ycode, 0)
	testing.expect_value(t, yout, "1\n2\n3\n")
}

@(test)
follow_jsonpath_where_to_formats_and_jq_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. `--jsonpath` live tailing + truncation.
	jppath := write_tmp_file(t, dir, "jp.ndjson", transmute([]u8)string("{\"a\":10}\n")); defer delete(jppath)
	jpcode, jpout, jperr := run_follow_live(t, {"--follow", "-c", "--jsonpath", "$.a", jppath}, jppath, proc(c: ^Follow_Driver_Ctx) {
		if !sync_buf_wait_contains(c.out, "10\n") { driver_fail(c, "missing jp 10"); return }
		if !append_bytes(c.path, transmute([]u8)string("{\"a\":20}\n")) { driver_fail(c, "append jp 20 failed"); return }
		if !sync_buf_wait_contains(c.out, "10\n20\n") { driver_fail(c, "missing jp 20"); return }
		if !truncate_bytes(c.path, transmute([]u8)string("{\"a\":30}\n")) { driver_fail(c, "truncate jp failed"); return }
		if !sync_buf_wait_contains(c.err, "file truncated\n") { driver_fail(c, "missing jp truncate"); return }
		if !sync_buf_wait_contains(c.out, "10\n20\n30\n") { driver_fail(c, "missing jp 30"); return }
		cli.follow_request_stop()
	})
	defer { delete(jpout); delete(jperr) }
	testing.expect_value(t, jpcode, 0)
	testing.expect_value(t, jpout, "10\n20\n30\n")

	// 2. `--where` on NDJSON reports exact `path:line:col:` across compaction & truncation.
	wpath := write_tmp_file(t, dir, "where.ndjson", transmute([]u8)string("{\"a\":1}\n")); defer delete(wpath)
	wcode, wout, werr := run_follow_live(t, {"--follow", "-c", "--where", ".a", wpath}, wpath, proc(c: ^Follow_Driver_Ctx) {
		if !sync_buf_wait_contains(c.out, ":1:6: 1\n") { driver_fail(c, "missing where line 1"); return }
		if !append_bytes(c.path, transmute([]u8)string("{\"a\":2}\n")) { driver_fail(c, "append where 2 failed"); return }
		if !sync_buf_wait_contains(c.out, ":2:6: 2\n") { driver_fail(c, "missing where line 2"); return }
		if !truncate_bytes(c.path, transmute([]u8)string("{\"a\":3}\n")) { driver_fail(c, "truncate where failed"); return }
		if !sync_buf_wait_contains(c.err, "file truncated\n") { driver_fail(c, "missing where truncate"); return }
		if !sync_buf_wait_contains(c.out, ":1:6: 3\n") { driver_fail(c, "missing where post-truncate line 1"); return }
		cli.follow_request_stop()
	})
	defer { delete(wout); delete(werr) }
	testing.expect_value(t, wcode, 0)
	expected_w := fmt.aprintf("%s:1:6: 1\n%s:2:6: 2\n%s:1:6: 3\n", wpath, wpath, wpath); defer delete(expected_w)
	testing.expect_value(t, wout, expected_w)

	// 2b. `--where` on CSV reports exact `path:line:col:` (not `byte N`).
	cwpath := write_tmp_file(t, dir, "where.csv", transmute([]u8)string("k,v\na,1\n")); defer delete(cwpath)
	cwcode, cwout, cwerr := run_follow_live(t, {"--follow", "-c", "--from", "csv", "--where", ".v", cwpath}, cwpath, proc(c: ^Follow_Driver_Ctx) {
		if !sync_buf_wait_contains(c.out, ":2:3: \"1\"\n") { driver_fail(c, "missing csv where line 2"); return }
		if !append_bytes(c.path, transmute([]u8)string("b,2\n")) { driver_fail(c, "append csv where 2 failed"); return }
		if !sync_buf_wait_contains(c.out, ":3:3: \"2\"\n") { driver_fail(c, "missing csv where line 3"); return }
		cli.follow_request_stop()
	})
	defer { delete(cwout); delete(cwerr) }
	testing.expect_value(t, cwcode, 0)
	expected_cw := fmt.aprintf("%s:2:3: \"1\"\n%s:3:3: \"2\"\n", cwpath, cwpath); defer delete(expected_cw)
	testing.expect_value(t, cwout, expected_cw)

	// 3. `--to csv` on growing NDJSON emits single header and flushes each appended batch without duplicate headers.
	tcpath := write_tmp_file(t, dir, "tocsv.ndjson", transmute([]u8)string("{\"a\":1,\"b\":\"x\"}\n")); defer delete(tcpath)
	tccode, tcout, tcerr := run_follow_live(t, {"--follow", "--to", "csv", ".", tcpath}, tcpath, proc(c: ^Follow_Driver_Ctx) {
		if !sync_buf_wait_contains(c.out, "a,b\n1,x\n") { driver_fail(c, "missing csv row 1"); return }
		if !append_bytes(c.path, transmute([]u8)string("{\"a\":2,\"b\":\"y\"}\n")) { driver_fail(c, "append csv 2 failed"); return }
		if !sync_buf_wait_contains(c.out, "a,b\n1,x\n2,y\n") { driver_fail(c, "missing csv row 2"); return }
		if !truncate_bytes(c.path, transmute([]u8)string("{\"a\":3,\"b\":\"z\"}\n")) { driver_fail(c, "truncate tocsv failed"); return }
		if !sync_buf_wait_contains(c.err, "file truncated\n") { driver_fail(c, "missing tocsv truncate"); return }
		if !sync_buf_wait_contains(c.out, "a,b\n1,x\n2,y\n3,z\n") { driver_fail(c, "missing csv row 3"); return }
		cli.follow_request_stop()
	})
	defer { delete(tcout); delete(tcerr) }
	testing.expect_value(t, tccode, 0)
	testing.expect_value(t, tcout, "a,b\n1,x\n2,y\n3,z\n")

	// 3b. `--to yaml` on growing NDJSON streams YAML documents with `---` separators across flushes.
	typath := write_tmp_file(t, dir, "toyaml.ndjson", transmute([]u8)string("{\"a\":1}\n")); defer delete(typath)
	tycode, tyout, tyerr := run_follow_live(t, {"--follow", "--to", "yaml", ".", typath}, typath, proc(c: ^Follow_Driver_Ctx) {
		if !sync_buf_wait_contains(c.out, "a: 1\n") { driver_fail(c, "missing yaml doc 1"); return }
		if !append_bytes(c.path, transmute([]u8)string("{\"a\":2}\n")) { driver_fail(c, "append yaml 2 failed"); return }
		if !sync_buf_wait_contains(c.out, "a: 1\n---\na: 2\n") { driver_fail(c, "missing yaml doc 2"); return }
		cli.follow_request_stop()
	})
	defer { delete(tyout); delete(tyerr) }
	testing.expect_value(t, tycode, 0)
	testing.expect_value(t, tyout, "a: 1\n---\na: 2\n")

	// 4. jq runtime error reports on stderr, continues tailing next record (exit 0 when later record succeeds,
	// exit 5 when the final record fails, matching jq/v2 semantics), and `halt` exits immediately.
	epath := write_tmp_file(t, dir, "jqerr.ndjson", transmute([]u8)string("{\"a\":1}\n")); defer delete(epath)
	ecode, eout, eerr := run_follow_live(t, {"--follow", "-c", ".a.b", epath}, epath, proc(c: ^Follow_Driver_Ctx) {
		if !sync_buf_wait_contains(c.err, "Cannot index number") { driver_fail(c, "missing jq runtime err"); return }
		if !append_bytes(c.path, transmute([]u8)string("{\"a\":{\"b\":9}}\n")) { driver_fail(c, "append valid 2 failed"); return }
		if !sync_buf_wait_contains(c.out, "9\n") { driver_fail(c, "did not continue past jq error"); return }
		cli.follow_request_stop()
	})
	defer { delete(eout); delete(eerr) }
	testing.expect_value(t, ecode, 0)
	testing.expect_value(t, eout, "9\n")
	testing.expect(t, strings.contains(eerr, "Cannot index number"), eerr)

	e2path := write_tmp_file(t, dir, "jqerr_last.ndjson", transmute([]u8)string("{\"a\":1}\n")); defer delete(e2path)
	e2code, e2out, e2err := run_follow_live(t, {"--follow", "-c", ".a.b", e2path}, e2path, proc(c: ^Follow_Driver_Ctx) {
		if !sync_buf_wait_contains(c.err, "Cannot index number") { driver_fail(c, "missing last jq runtime err"); return }
		cli.follow_request_stop()
	})
	defer { delete(e2out); delete(e2err) }
	testing.expect_value(t, e2code, 5)
	testing.expect_value(t, e2out, "")
	testing.expect(t, strings.contains(e2err, "Cannot index number"), e2err)

	hpath := write_tmp_file(t, dir, "halt.ndjson", transmute([]u8)string("{\"a\":1}\n")); defer delete(hpath)
	hcode, hout, herr := run_follow_live(t, {"--follow", "-c", "halt_error(7)", hpath}, hpath, proc(_: ^Follow_Driver_Ctx) {})
	defer { delete(hout); delete(herr) }
	testing.expect_value(t, hcode, 7)
}

when ODIN_OS != .Windows {
	@(test)
	follow_unix_log_rotation :: proc(t: ^testing.T) {
		testkit.deadline(t)
		dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

		path := write_tmp_file(t, dir, "app.ndjson", transmute([]u8)string("{\"a\":1}\n")); defer delete(path)
		old_path := join_path(t, dir, "app.ndjson.1"); defer delete(old_path)

		code, out, err := run_follow_live(t, {"--follow", "-c", "--from", "ndjson", ".a", path}, path, proc(c: ^Follow_Driver_Ctx) {
			if !sync_buf_wait_contains(c.out, "1\n") { driver_fail(c, "missing initial 1"); return }
			// Append one final line to old inode, then rotate by renaming and creating a fresh inode at `path`.
			if !append_bytes(c.path, transmute([]u8)string("{\"a\":2}\n")) { driver_fail(c, "append old inode failed"); return }
			if rerr := os.rename(c.path, c.aux); rerr != nil { driver_fail(c, "rename failed"); return }
			if !truncate_bytes(c.path, transmute([]u8)string("{\"a\":3}\n")) { driver_fail(c, "create rotated file failed"); return }
			if !sync_buf_wait_contains(c.err, "file replaced\n") { driver_fail(c, "missing file replaced"); return }
			if !sync_buf_wait_contains(c.out, "1\n2\n3\n") { driver_fail(c, "missing drained 2 or rotated 3"); return }
			if !append_bytes(c.path, transmute([]u8)string("{\"a\":4}\n")) { driver_fail(c, "append rotated 4 failed"); return }
			if !sync_buf_wait_contains(c.out, "1\n2\n3\n4\n") { driver_fail(c, "missing rotated 4"); return }
			cli.follow_request_stop()
		}, aux = old_path)
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, "1\n2\n3\n4\n")
		testing.expect(t, strings.contains(err, "file replaced\n"), err)
	}

	@(test)
	follow_closed_anonymous_pipe_stops_at_eof :: proc(t: ^testing.T) {
		testkit.deadline(t)
		sync.mutex_guard(&stop_signal_test_lock)
		cli.follow_reset_stop()
		defer cli.follow_reset_stop()

		r, w, perr := os.pipe()
		testing.expectf(t, perr == nil, "os.pipe failed: %v", perr)
		if perr != nil { return }
		defer os.close(r)

		payload := "{\"a\":1}\n{\"a\":2}"
		_, werr := os.write_string(w, payload)
		testing.expectf(t, werr == nil, "pipe write failed: %v", werr)
		os.close(w)

		fd_path := fmt.aprintf("/dev/fd/%d", int(os.fd(r)))
		defer delete(fd_path)

		// Must read both records and stop cleanly at EOF without waiting for `follow_request_stop()`.
		res := invoke({"--follow", "-c", "--from", "ndjson", ".a", fd_path})
		defer run_out_destroy(&res)
		testing.expect_value(t, res.code, 0)
		testing.expect_value(t, res.stdout, "1\n2\n")
		testing.expect_value(t, res.stderr, "")
	}
}

@(test)
follow_max_memory_enforced_on_unterminated_line :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	big := make([]u8, 16384)
	defer delete(big)
	for i in 0 ..< len(big) { big[i] = 'x' }

	// 1. NDJSON `--follow --max-memory` refuses an unterminated line exceeding the budget (exit 5).
	jpath := write_tmp_file(t, dir, "huge.ndjson", big)
	defer delete(jpath)
	jcode, jout, jerr := run_follow_live(t, {"--follow", "-c", "--from", "ndjson", "--max-memory", "4096", ".", jpath}, jpath, proc(_: ^Follow_Driver_Ctx) {})
	defer { delete(jout); delete(jerr) }
	testing.expect_value(t, jcode, 5)
	testing.expect(t, strings.contains(jerr, "memory limit"), jerr)

	// 2. Raw-input `--follow -R --max-memory` enforces the same budget on an unterminated line (exit 5).
	rpath := write_tmp_file(t, dir, "huge.txt", big)
	defer delete(rpath)
	rcode, rout, rerr := run_follow_live(t, {"--follow", "-R", "--max-memory", "4096", ".", rpath}, rpath, proc(_: ^Follow_Driver_Ctx) {})
	defer { delete(rout); delete(rerr) }
	testing.expect_value(t, rcode, 5)
	testing.expect(t, strings.contains(rerr, "memory limit"), rerr)
}

@(test)
follow_sql_stream_limit_and_offset :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Streaming SQL `WHERE ... LIMIT 2` stops `--follow` cleanly once 2 matching rows arrive (no stop signal needed).
	{
		path := write_tmp_file(t, dir, "events.ndjson", transmute([]u8)string(
			"{\"id\":1,\"level\":\"info\"}\n{\"id\":2,\"level\":\"err\"}\n",
		)); defer delete(path)

		code, out, err := run_follow_live(
			t,
			{"--follow", "-c", "--from", "ndjson", "--sql", `SELECT id, level FROM _ WHERE level = 'err' LIMIT 2`, path},
			path,
			proc(c: ^Follow_Driver_Ctx) {
				if !sync_buf_wait_contains(c.out, `{"id":2,"level":"err"}` + "\n") {
					driver_fail(c, "missing first matching SQL row")
					return
				}
				if !append_bytes(c.path, transmute([]u8)string(
					"{\"id\":3,\"level\":\"info\"}\n{\"id\":4,\"level\":\"err\"}\n{\"id\":5,\"level\":\"err\"}\n",
				)) {
					driver_fail(c, "append failed")
					return
				}
			},
		)
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, "{\"id\":2,\"level\":\"err\"}\n{\"id\":4,\"level\":\"err\"}\n")
		testing.expect_value(t, err, "")
	}

	// 2. Streaming SQL `OFFSET 1 LIMIT 2` skips the first matching row, emits the next 2, and exits cleanly.
	{
		path := write_tmp_file(t, dir, "off.ndjson", transmute([]u8)string(
			"{\"id\":10}\n{\"id\":20}\n",
		)); defer delete(path)

		code, out, err := run_follow_live(
			t,
			{"--follow", "-c", "--from", "ndjson", "--sql", `SELECT id FROM _ WHERE id >= 10 OFFSET 1 LIMIT 2`, path},
			path,
			proc(c: ^Follow_Driver_Ctx) {
				if !sync_buf_wait_contains(c.out, "{\"id\":20}\n") {
					driver_fail(c, "missing post-offset row 20")
					return
				}
				if !append_bytes(c.path, transmute([]u8)string("{\"id\":30}\n{\"id\":40}\n")) {
					driver_fail(c, "append failed")
					return
				}
			},
		)
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, "{\"id\":20}\n{\"id\":30}\n")
		testing.expect_value(t, err, "")
	}

	// 3. `LIMIT 0` exits immediately on an empty followed file without hanging.
	{
		empty_p := write_tmp_file(t, dir, "empty.ndjson", nil); defer delete(empty_p)
		code, out, err := run_follow_live(
			t,
			{"--follow", "-c", "--from", "ndjson", "--sql", `SELECT id FROM _ LIMIT 0`, empty_p},
			empty_p,
			proc(_: ^Follow_Driver_Ctx) {},
		)
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, "")
		testing.expect_value(t, err, "")
	}

	// 4. Blocking SQL clauses combined with `LIMIT` (`ORDER BY`, `GROUP BY`, `DISTINCT`) remain rejected with exit 2.
	{
		path := write_tmp_file(t, dir, "blk.ndjson", transmute([]u8)string("{\"id\":1}\n")); defer delete(path)
		for q in ([]string{
			`SELECT id FROM _ ORDER BY id LIMIT 2`,
			`SELECT id, COUNT(*) FROM _ GROUP BY id LIMIT 2`,
			`SELECT DISTINCT id FROM _ LIMIT 2`,
		}) {
			r := invoke({"--follow", "--from", "ndjson", "--sql", q, path})
			defer run_out_destroy(&r)
			testing.expectf(t, r.code == 2, "expected exit 2 for %q, got %d (stderr=%q)", q, r.code, r.stderr)
			testing.expect(t, strings.contains(r.stderr, "blocking SQL"), r.stderr)
		}
	}
}

@(test)
follow_directory_glob_discovery_rotation_and_removal :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Follow a glob pattern (`<dir>/*.ndjson`): initial file tailed, newly created matching file
	//    discovered and tailed, non-matching file ignored, source switch emitted on stderr while
	//    stdout stays valid NDJSON/records, deleted file drained & closed cleanly.
	{
		sub := join_path(t, dir, "glob_logs"); defer delete(sub)
		testing.expect(t, os.make_directory(sub) == nil, "mkdir glob_logs")
		f1 := write_tmp_file(t, sub, "a.ndjson", transmute([]u8)string("{\"src\":\"a\",\"n\":1}\n")); defer delete(f1)
		f2 := join_path(t, sub, "b.ndjson"); defer delete(f2)
		ignored := write_tmp_file(t, sub, "ignore.txt", transmute([]u8)string("not json\n")); defer delete(ignored)
		glob_pat := join_path(t, sub, "*.ndjson"); defer delete(glob_pat)

		code, out, err := run_follow_live(t, {"--follow", "-c", "--from", "ndjson", ".n", glob_pat}, f1, proc(c: ^Follow_Driver_Ctx) {
			if !sync_buf_wait_contains(c.out, "1\n") { driver_fail(c, "missing initial a=1"); return }
			// Create a new matching file `b.ndjson`.
			if !truncate_bytes(c.aux, transmute([]u8)string("{\"src\":\"b\",\"n\":2}\n")) { driver_fail(c, "create b.ndjson failed"); return }
			if !sync_buf_wait_contains(c.err, "following new file\n") { driver_fail(c, "missing following new file notice"); return }
			if !sync_buf_wait_contains(c.err, "switched source\n") { driver_fail(c, "missing switched source notice"); return }
			if !sync_buf_wait_contains(c.out, "1\n2\n") { driver_fail(c, "missing b=2"); return }
			// Append to `a.ndjson` again, then remove `b.ndjson` (Windows cannot unlink an open file without FILE_SHARE_DELETE).
			if !append_bytes(c.path, transmute([]u8)string("{\"src\":\"a\",\"n\":3}\n")) { driver_fail(c, "append a=3 failed"); return }
			if !sync_buf_wait_contains(c.out, "1\n2\n3\n") { driver_fail(c, "missing a=3"); return }
			when ODIN_OS != .Windows {
				if rerr := os.remove(c.aux); rerr != nil { driver_fail(c, "remove b.ndjson failed"); return }
				if !sync_buf_wait_contains(c.err, "file removed\n") { driver_fail(c, "missing file removed notice"); return }
			}
			cli.follow_request_stop()
		}, aux = f2)
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, "1\n2\n3\n")
		testing.expect(t, strings.contains(err, "following new file\n"), err)
		testing.expect(t, strings.contains(err, "switched source\n"), err)
		when ODIN_OS != .Windows {
			testing.expect(t, strings.contains(err, "file removed\n"), err)
		}
	}

	// 2. Follow a directory directly (`stury --follow -c . <dir>`): discovers initial and newly added
	//    files, handles rotation/replacement cleanly, and terminates cleanly.
	{
		sub := join_path(t, dir, "dir_logs"); defer delete(sub)
		testing.expect(t, os.make_directory(sub) == nil, "mkdir dir_logs")
		f1 := write_tmp_file(t, sub, "first.ndjson", transmute([]u8)string("{\"v\":10}\n")); defer delete(f1)
		f2 := join_path(t, sub, "second.ndjson"); defer delete(f2)

		code, out, err := run_follow_live(t, {"--follow", "-c", ".v", sub}, f1, proc(c: ^Follow_Driver_Ctx) {
			if !sync_buf_wait_contains(c.out, "10\n") { driver_fail(c, "missing initial 10"); return }
			if !truncate_bytes(c.aux, transmute([]u8)string("{\"v\":20}\n")) { driver_fail(c, "create second.ndjson failed"); return }
			if !sync_buf_wait_contains(c.out, "10\n20\n") { driver_fail(c, "missing second 20"); return }
			when ODIN_OS != .Windows {
				// Rotate `first.ndjson` via rename + recreate in watched directory.
				rot_old := fmt.aprintf("%s.1", c.path); defer delete(rot_old)
				if !append_bytes(c.path, transmute([]u8)string("{\"v\":30}\n")) { driver_fail(c, "append pre-rot 30 failed"); return }
				if rerr := os.rename(c.path, rot_old); rerr != nil { driver_fail(c, "rename first failed"); return }
				if !truncate_bytes(c.path, transmute([]u8)string("{\"v\":40}\n")) { driver_fail(c, "create rotated first failed"); return }
				if !sync_buf_wait_contains(c.err, "file replaced\n") { driver_fail(c, "missing dir file replaced"); return }
				if !sync_buf_wait_contains(c.out, "40\n") { driver_fail(c, "missing rotated 40"); return }
			}
			cli.follow_request_stop()
		}, aux = f2)
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect(t, strings.contains(out, "10\n"), out)
		testing.expect(t, strings.contains(out, "20\n"), out)
		when ODIN_OS != .Windows {
			testing.expect(t, strings.contains(out, "30\n"), out)
			testing.expect(t, strings.contains(out, "40\n"), out)
			testing.expect(t, strings.contains(err, "file replaced\n"), err)
		}
		testing.expect(t, strings.contains(err, "following new file\n"), err)
	}

	// 3. Follow multiple explicit file paths (`stury --follow -c .a f1 f2`).
	{
		f1 := write_tmp_file(t, dir, "m1.ndjson", transmute([]u8)string("{\"a\":100}\n")); defer delete(f1)
		f2 := write_tmp_file(t, dir, "m2.ndjson", transmute([]u8)string("{\"a\":200}\n")); defer delete(f2)
		code, out, err := run_follow_live(t, {"--follow", "-c", ".a", f1, f2}, f1, proc(c: ^Follow_Driver_Ctx) {
			if !sync_buf_wait_contains(c.out, "100\n200\n") { driver_fail(c, "missing initial 100 and 200"); return }
			if !append_bytes(c.path, transmute([]u8)string("{\"a\":300}\n")) { driver_fail(c, "append m1 300 failed"); return }
			if !sync_buf_wait_contains(c.out, "100\n200\n300\n") { driver_fail(c, "missing m1 300"); return }
			cli.follow_request_stop()
		}, aux = f2)
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, "100\n200\n300\n")
		testing.expect(t, strings.contains(err, "switched source\n"), err)
	}

	// 4. Recursive glob (`<dir>/**/*.ndjson`) discovers files in newly created subdirectories,
	//    and raw input (`-R`) works with glob patterns (`<dir>/*.log`).
	{
		rdir := join_path(t, dir, "rec_logs"); defer delete(rdir)
		testing.expect(t, os.make_directory(rdir) == nil, "mkdir rec_logs")
		nested := join_path(t, rdir, "sub"); defer delete(nested)
		testing.expect(t, os.make_directory(nested) == nil, "mkdir rec_logs/sub")
		f1 := write_tmp_file(t, rdir, "root.ndjson", transmute([]u8)string("{\"k\":\"r\"}\n")); defer delete(f1)
		f2 := join_path(t, nested, "leaf.ndjson"); defer delete(f2)
		rec_pat := join_path(t, rdir, "**/*.ndjson"); defer delete(rec_pat)

		code, out, err := run_follow_live(t, {"--follow", "-c", ".k", rec_pat}, f1, proc(c: ^Follow_Driver_Ctx) {
			if !sync_buf_wait_contains(c.out, "\"r\"\n") { driver_fail(c, "missing root r"); return }
			if !truncate_bytes(c.aux, transmute([]u8)string("{\"k\":\"l\"}\n")) { driver_fail(c, "create leaf failed"); return }
			if !sync_buf_wait_contains(c.out, "\"r\"\n\"l\"\n") { driver_fail(c, "missing leaf l"); return }
			cli.follow_request_stop()
		}, aux = f2)
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, "\"r\"\n\"l\"\n")
		testing.expect(t, strings.contains(err, "following new file\n"), err)
	}

	// 5. Raw input (`-R`) with glob pattern and `-g` filter on a directory, plus missing glob base dir rejection.
	{
		ldir := join_path(t, dir, "raw_logs"); defer delete(ldir)
		testing.expect(t, os.make_directory(ldir) == nil, "mkdir raw_logs")
		l1 := write_tmp_file(t, ldir, "app.log", transmute([]u8)string("alpha\n")); defer delete(l1)
		l2 := join_path(t, ldir, "worker.log"); defer delete(l2)
		lpat := join_path(t, ldir, "*.log"); defer delete(lpat)

		code, out, err := run_follow_live(t, {"--follow", "-R", ".", lpat}, l1, proc(c: ^Follow_Driver_Ctx) {
			if !sync_buf_wait_contains(c.out, "\"alpha\"\n") { driver_fail(c, "missing alpha"); return }
			if !truncate_bytes(c.aux, transmute([]u8)string("beta\n")) { driver_fail(c, "create worker.log failed"); return }
			if !sync_buf_wait_contains(c.out, "\"alpha\"\n\"beta\"\n") { driver_fail(c, "missing beta"); return }
			cli.follow_request_stop()
		}, aux = l2)
		defer { delete(out); delete(err) }
		testing.expect_value(t, code, 0)
		testing.expect_value(t, out, "\"alpha\"\n\"beta\"\n")
		testing.expect(t, strings.contains(err, "following new file\n"), err)

		sync.mutex_guard(&stop_signal_test_lock)
		cli.follow_reset_stop()
		defer cli.follow_reset_stop()
		missing_glob := join_path(t, dir, "no_such_dir/*.ndjson"); defer delete(missing_glob)
		rm := invoke({"--follow", ".", missing_glob}); defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 2)
		testing.expect(t, strings.contains(rm.stderr, "Could not open directory"), rm.stderr)
	}
}

@(test)
follow_multi_rotation_reopen_resilience_and_retired_prune :: proc(t: ^testing.T) {
	testkit.deadline(t)
	when ODIN_OS == .Windows {
		return
	}
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sub := join_path(t, dir, "rot_resilience"); defer delete(sub)
	testing.expect(t, os.make_directory(sub) == nil, "mkdir rot_resilience")

	app_path := write_tmp_file(t, sub, "app.ndjson", transmute([]u8)string("{\"v\":1}\n")); defer delete(app_path)
	bak_path := join_path(t, sub, "app.ndjson.bak"); defer delete(bak_path)
	glob_pat := join_path(t, sub, "*.ndjson"); defer delete(glob_pat)

	// Rename `app.ndjson` -> `app.ndjson.bak` and atomically move an unreadable (`000`) replacement
	// file to `app.ndjson` so rotation reopen fails transiently with EACCES. Appending `{"v":2}\n`
	// to the old inode must still stream cleanly (proving `draining_final` did not poison the active
	// stream). Restoring read permissions must then cleanly trigger `file replaced` and emit `3\n`.
	code, out, err := run_follow_live(t, {"--follow", "-c", "--from", "ndjson", ".v", glob_pat}, app_path, proc(c: ^Follow_Driver_Ctx) {
		if !sync_buf_wait_contains(c.out, "1\n") { driver_fail(c, "missing initial 1"); return }
		staged := fmt.aprintf("%s.next", c.path); defer delete(staged)
		if !truncate_bytes(staged, transmute([]u8)string("{\"v\":3}\n")) { driver_fail(c, "create staged failed"); return }
		if cerr := os.chmod(staged, {}); cerr != os.ERROR_NONE { driver_fail(c, "chmod 000 staged failed"); return }
		// Check whether chmod 000 actually blocks reads (e.g. non-root user).
		blocks_read := false
		if tf, terr := os.open(staged, {.Read}); terr != nil {
			blocks_read = true
		} else {
			os.close(tf)
		}
		if rerr := os.rename(c.path, c.aux); rerr != nil { _ = os.chmod(staged, {.Read_User, .Write_User}); driver_fail(c, "rename to bak failed"); return }
		if rerr := os.rename(staged, c.path); rerr != nil { _ = os.chmod(staged, {.Read_User, .Write_User}); driver_fail(c, "rename staged to app failed"); return }
		if blocks_read {
			// Wait for multiple poll ticks to observe the new inode and hit transient open failure.
			time.sleep(90 * time.Millisecond)
			if !append_bytes(c.aux, transmute([]u8)string("{\"v\":2}\n")) {
				_ = os.chmod(c.path, {.Read_User, .Write_User})
				driver_fail(c, "append 2 to old inode failed")
				return
			}
			if !sync_buf_wait_contains(c.out, "1\n2\n") {
				_ = os.chmod(c.path, {.Read_User, .Write_User})
				driver_fail(c, "old inode stream was poisoned by failed rotation reopen")
				return
			}
		} else {
			if !append_bytes(c.aux, transmute([]u8)string("{\"v\":2}\n")) { driver_fail(c, "append 2 failed"); return }
		}
		if cerr := os.chmod(c.path, {.Read_User, .Write_User}); cerr != os.ERROR_NONE { driver_fail(c, "chmod 600 app failed"); return }
		if !sync_buf_wait_contains(c.err, "file replaced\n") { driver_fail(c, "missing file replaced notice"); return }
		if !sync_buf_wait_contains(c.out, "3\n") { driver_fail(c, "missing 3 after replacement"); return }
		// Rotate again to a matching glob name `app.ndjson.old.ndjson`, verify it is NOT re-read, then unlink it.
		old_match := fmt.aprintf("%s.old.ndjson", c.path); defer delete(old_match)
		if rerr := os.rename(c.path, old_match); rerr != nil { driver_fail(c, "rename to old_match failed"); return }
		if !truncate_bytes(c.path, transmute([]u8)string("{\"v\":4}\n")) { driver_fail(c, "create 4 failed"); return }
		if !sync_buf_wait_contains(c.out, "4\n") { driver_fail(c, "missing 4 after second rotation"); return }
		time.sleep(60 * time.Millisecond)
		_ = os.remove(old_match)
		time.sleep(60 * time.Millisecond)
		cli.follow_request_stop()
	}, aux = bak_path)
	defer { delete(out); delete(err) }
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.contains(out, "1\n"), out)
	testing.expect(t, strings.contains(out, "3\n"), out)
	testing.expect(t, strings.contains(out, "4\n"), out)
	testing.expect(t, strings.count(out, "3\n") == 1, out)
	testing.expect(t, strings.contains(err, "file replaced\n"), err)
}

@(test)
follow_single_file_positional_arg :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	log_path := write_tmp_file(t, dir, "app.log", transmute([]u8)string("{\"level\":\"info\"}\n")); defer delete(log_path)

	// Single existing file argument with `--follow` uses identity filter `.`.
	code, out, err := run_follow_script(t, {"--follow", "-c", log_path}, log_path, {
		{.Wait_Out, "{\"level\":\"info\"}\n", nil, 0},
		{.Append, "{\"level\":\"warn\"}\n", nil, 0},
		{.Wait_Out, "{\"level\":\"info\"}\n{\"level\":\"warn\"}\n", nil, 0},
	})
	defer { delete(out); delete(err) }
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out, "{\"level\":\"info\"}\n{\"level\":\"warn\"}\n")

	// Explicit filter plus file still selects `.level`.
	code2, out2, err2 := run_follow_script(t, {"--follow", "-c", ".level", log_path}, log_path, {
		{.Wait_Out, "\"info\"\n\"warn\"\n", nil, 0},
	})
	defer { delete(out2); delete(err2) }
	testing.expect_value(t, code2, 0)
	testing.expect_value(t, out2, "\"info\"\n\"warn\"\n")
}
