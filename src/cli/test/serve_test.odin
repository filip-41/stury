#+build darwin, linux, freebsd, openbsd, netbsd
package cli_tests

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:io"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "stury:cli"
import "stury:testkit"

// Serializes live `stury serve` tests that share the process-wide stop flag / signal handlers.
@(private = "package")
serve_test_lock: sync.Mutex

@(private = "file")
Serve_Null_Writer :: proc() -> io.Writer {
	stream_proc :: proc(_: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		#partial switch mode {
		case .Query: return io.query_utility({.Write})
		case .Write: return i64(len(p)), .None
		}
		return 0, .Empty
	}
	return {procedure = stream_proc}
}

@(private = "file")
make_test_sock_path :: proc(t: ^testing.T, dir: string, alloc := context.allocator) -> (path: string, owned_in_tmp: bool) {
	cand := join_path(t, dir, "s.sock")
	if len(cand) <= 95 {
		return cand, false
	}
	delete(cand, alloc)
	p := fmt.aprintf("/tmp/stury_srv_%x.sock", rand.uint64(), allocator = alloc)
	return p, true
}

@(private = "file")
unix_connect :: proc(sock_path: string, timeout_ms := i64(3000)) -> posix.FD {
	addr: posix.sockaddr_un
	addr.sun_family = .UNIX
	copy(addr.sun_path[:], sock_path)
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(addr))
	}
	deadline := time.tick_now()
	limit := time.Duration(timeout_ms) * time.Millisecond
	for {
		fd := posix.socket(.UNIX, .STREAM)
		if fd < 0 {
			return -1
		}
		if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK {
			return fd
		}
		posix.close(fd)
		if time.tick_since(deadline) >= limit {
			return -1
		}
		time.sleep(10 * time.Millisecond)
	}
}

@(private = "file")
sock_send_all :: proc(fd: posix.FD, data: []u8) -> bool {
	left := data
	for len(left) > 0 {
		n := posix.send(fd, raw_data(left), c.size_t(len(left)), {})
		if n <= 0 {
			if n < 0 && posix.errno() == .EINTR {
				continue
			}
			return false
		}
		left = left[int(n):]
	}
	return true
}

@(private = "file")
sock_read_line :: proc(fd: posix.FD, buf: ^[dynamic]u8, timeout_ms := i32(4000), alloc := context.allocator) -> (line: string, ok: bool) {
	deadline := time.tick_now()
	limit := time.Duration(timeout_ms) * time.Millisecond
	tmp: [2048]u8
	for {
		for i := 0; i < len(buf^); i += 1 {
			if buf[i] == '\n' {
				out := strings.clone(string(buf[:i]), alloc)
				rem := len(buf^) - (i + 1)
				if rem > 0 {
					copy(buf[:rem], buf[i + 1:])
				}
				resize(buf, rem)
				return out, true
			}
		}
		elapsed := time.tick_since(deadline)
		if elapsed >= limit {
			return "", false
		}
		pfd := [1]posix.pollfd{{fd = fd, events = {.IN}}}
		pr := posix.poll(raw_data(pfd[:]), 1, 25)
		if pr < 0 {
			if posix.errno() == .EINTR { continue }
			return "", false
		}
		if pr == 0 {
			continue
		}
		n := posix.recv(fd, raw_data(tmp[:]), c.size_t(len(tmp)), {})
		if n <= 0 {
			if n < 0 && posix.errno() == .EINTR { continue }
			return "", false
		}
		append(buf, ..tmp[:int(n)])
	}
}

@(private = "file")
sock_rpc :: proc(fd: posix.FD, rbuf: ^[dynamic]u8, req_line: string, alloc := context.allocator) -> (resp: string, ok: bool) {
	// Send the full NDJSON frame in one write so the server cannot close early on an oversized frame
	// between `req_line` and `'\n'`; if the peer already closed after writing an error, still drain the reply.
	frame := make([]u8, len(req_line) + 1, alloc)
	defer delete(frame, alloc)
	copy(frame, req_line)
	frame[len(req_line)] = '\n'
	sent_ok := sock_send_all(fd, frame)
	timeout_ms :: 20000 when ODIN_SANITIZER_FLAGS != {} else 4000
	resp, ok = sock_read_line(fd, rbuf, timeout_ms, alloc)
	if !ok && !sent_ok {
		return "", false
	}
	return resp, ok
}

@(private = "file")
Serve_Driver_Ctx :: struct {
	sock_path: string,
	dir:       string,
	action:    proc(ctx: ^Serve_Driver_Ctx),
	fail_buf:  [512]u8,
	fail_n:    int,
	alloc:     runtime.Allocator,
}

@(private = "file")
serve_fail :: proc(ctx: ^Serve_Driver_Ctx, msg: string) {
	if ctx.fail_n == 0 {
		n := min(len(msg), len(ctx.fail_buf))
		copy(ctx.fail_buf[:n], msg[:n])
		ctx.fail_n = n
	}
	cli.serve_request_stop()
}

@(private = "file")
run_serve_live :: proc(
	t: ^testing.T,
	args: []string,
	sock_path: string,
	dir: string,
	action: proc(ctx: ^Serve_Driver_Ctx),
	alloc := context.allocator,
) -> int {
	sync.mutex_guard(&serve_test_lock)
	cli.serve_reset_stop()
	defer cli.serve_reset_stop()

	ctx := Serve_Driver_Ctx{
		sock_path = sock_path,
		dir       = dir,
		action    = action,
		alloc     = runtime.heap_allocator(),
	}

	driver := thread.create(proc(th: ^thread.Thread) {
		c := (^Serve_Driver_Ctx)(th.data)
		context.allocator = c.alloc
		c.action(c)
	})
	testing.expect(t, driver != nil, "failed to create serve driver thread")
	if driver == nil {
		return -1
	}
	driver.data = &ctx
	thread.start(driver)

	code := cli.run_cli(args, nil, Serve_Null_Writer(), Serve_Null_Writer(), false, false, alloc)

	cli.serve_request_stop()
	thread.join(driver)
	thread.destroy(driver)

	if ctx.fail_n > 0 {
		testing.expectf(t, false, "serve driver failed: %s", string(ctx.fail_buf[:ctx.fail_n]))
	}
	return code
}

@(test)
serve_cli_validation_and_help :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Help output
	{
		rh := invoke({"serve", "--help"}); defer run_out_destroy(&rh)
		testing.expect_value(t, rh.code, 0)
		for tok in ([?]string{"--socket", "--max-cache", "--max-request-bytes", "--idle-timeout", "--conn-timeout", "--max-conns", "--allow-files"}) {
			testing.expectf(t, strings.contains(rh.stdout, tok), "serve --help missing %q", tok)
		}
	}
	{
		rm := invoke({"--help"}); defer run_out_destroy(&rm)
		testing.expect_value(t, rm.code, 0)
		testing.expect(t, strings.contains(rm.stdout, "serve"), rm.stdout)
	}

	long_path := strings.repeat("a", 120); defer delete(long_path)
	bad_cases := [?][]string{
		{"serve"},
		{"serve", "--socket", ""},
		{"serve", "--socket", long_path},
		{"serve", "--socket", "/tmp/x.sock", "extra"},
		{"serve", "--socket", "/tmp/x.sock", "-c"},
		{"serve", "--socket", "/tmp/x.sock", "--compact-output"},
		{"serve", "--socket", "/tmp/x.sock", "--threads", "2"},
		{"serve", "--socket", "/tmp/x.sock", "-L", ""},
		{"serve", "--socket", "/tmp/x.sock", "--library-path", ""},
		{"serve", "--socket", "/tmp/x.sock", "--max-conns", "0"},
		{"serve", "--socket", "/tmp/x.sock", "--max-conns", "5000"},
		{"serve", "--socket", "/tmp/x.sock", "--idle-timeout", "9999999999999999"},
		{"serve", "--socket", "/tmp/x.sock", "--conn-timeout", "9999999999999999"},
		{"serve", "--socket", "/tmp/x.sock", "--max-request-bytes", "0"},
		{"serve", "--socket", "/tmp/x.sock", "--max-cache", "-1"},
		{"--socket", "/tmp/x.sock", "."},
		{"check", "--allow-files"},
	}
	for args in bad_cases {
		r := invoke(args); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 2, "args=%v: expected exit 2, got %d (stderr=%q)", args, r.code, r.stderr)
		testing.expectf(t, r.stderr != "", "args=%v: expected stderr", args)
	}
}

@(test)
serve_socket_hygiene_clobber_stale_and_perms :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Refuse to clobber an existing regular file (always uses a short <=95 byte path so never skipped).
	reg_file := write_tmp_file(t, dir, "keep.txt", transmute([]u8)string("important-data"))
	reg_in_tmp := false
	if len(reg_file) > 95 {
		delete(reg_file)
		reg_file = fmt.aprintf("/tmp/stury_keep_%x.txt", rand.uint64())
		reg_in_tmp = true
		testing.expect(t, os.write_entire_file(reg_file, transmute([]u8)string("important-data")) == nil, "write tmp keep file")
	}
	defer {
		if reg_in_tmp { _ = os.remove(reg_file) }
		delete(reg_file)
	}
	{
		r := invoke({"serve", "--socket", reg_file}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "not a socket"), r.stderr)
		got, rerr := os.read_entire_file(reg_file, context.allocator)
		testing.expect(t, rerr == nil, "regular file should still exist")
		defer delete(got)
		testing.expect_value(t, string(got), "important-data")
	}

	// 2. Create a stale Unix socket (bind then close without unlink), verify server unlinks and binds with 0600,
	//    rejects a second concurrent server on the same path, and unlinks cleanly on shutdown.
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	{
		sfd := posix.socket(.UNIX, .STREAM)
		testing.expect(t, sfd >= 0, "create stale socket")
		addr: posix.sockaddr_un
		addr.sun_family = .UNIX
		copy(addr.sun_path[:], sock_path)
		when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
			addr.sun_len = c.uchar(size_of(addr))
		}
		testing.expect(t, posix.bind(sfd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK, "bind stale socket")
		posix.close(sfd)
	}

	code := run_serve_live(t, {"serve", "--socket", sock_path}, sock_path, dir, proc(ctx: ^Serve_Driver_Ctx) {
		fd := unix_connect(ctx.sock_path)
		if fd < 0 { serve_fail(ctx, "failed to connect to server over stale socket"); return }
		defer posix.close(fd)

		// Verify owner-only 0600 permissions.
		cstr, _ := strings.clone_to_cstring(ctx.sock_path)
		defer delete(cstr)
		st: posix.stat_t
		if posix.lstat(cstr, &st) != .OK {
			serve_fail(ctx, "lstat failed on live socket")
			return
		}
		perms := st.st_mode & (posix.S_IRWXU | posix.S_IRWXG | posix.S_IRWXO)
		if perms != {.IRUSR, .IWUSR} {
			serve_fail(ctx, "socket permissions are not 0600")
			return
		}

		// Verify a second server refuses to hijack an active socket.
		r2 := cli.run_cli({"serve", "--socket", ctx.sock_path}, nil, Serve_Null_Writer(), Serve_Null_Writer(), false, false, ctx.alloc)
		if r2 != 2 {
			serve_fail(ctx, "second server should exit 2 when socket is already in use")
			return
		}

		rbuf := make([dynamic]u8, ctx.alloc)
		defer delete(rbuf)
		resp, ok := sock_rpc(fd, &rbuf, `{"id":1,"op":"ping"}`, ctx.alloc)
		defer delete(resp, ctx.alloc)
		if !ok || !strings.contains(resp, `"ok":true`) {
			serve_fail(ctx, "ping failed after stale socket takeover")
			return
		}
		cli.serve_request_stop()
	})
	testing.expect_value(t, code, 0)

	// Verify socket file was unlinked on clean shutdown.
	cstr, _ := strings.clone_to_cstring(sock_path)
	defer delete(cstr)
	st: posix.stat_t
	testing.expect(t, posix.lstat(cstr, &st) != .OK, "socket should be unlinked after clean shutdown")
}

@(test)
serve_ping_stats_compile_and_lru_eviction :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	// Test with --max-cache 2 to exercise hit/miss + LRU eviction across jq, jsonpath, sql, schema.
	code := run_serve_live(t, {"serve", "--socket", sock_path, "--max-cache", "2"}, sock_path, dir, proc(ctx: ^Serve_Driver_Ctx) {
		fd := unix_connect(ctx.sock_path)
		if fd < 0 { serve_fail(ctx, "connect failed"); return }
		defer posix.close(fd)

		rbuf := make([dynamic]u8, ctx.alloc)
		defer delete(rbuf)

		check_rpc :: proc(ctx: ^Serve_Driver_Ctx, fd: posix.FD, rbuf: ^[dynamic]u8, req: string, must_contain: []string) -> bool {
			resp, ok := sock_rpc(fd, rbuf, req, ctx.alloc)
			defer delete(resp, ctx.alloc)
			if !ok {
				serve_fail(ctx, fmt.aprintf("rpc failed for %s", req, allocator = ctx.alloc))
				return false
			}
			for needle in must_contain {
				if !strings.contains(resp, needle) {
					serve_fail(ctx, fmt.aprintf("req=%s got=%s missing=%s", req, resp, needle, allocator = ctx.alloc))
					return false
				}
			}
			return true
		}

		// Ping with string id, int id, omitted id.
		if !check_rpc(ctx, fd, &rbuf, `{"id":"p1","op":"ping"}`, {`"id":"p1"`, `"ok":true`, `"version":`}) { return }
		if !check_rpc(ctx, fd, &rbuf, `{"id":42,"op":"ping"}`, {`"id":42`, `"ok":true`}) { return }
		if !check_rpc(ctx, fd, &rbuf, `{"op":"ping"}`, {`"ok":true`, `"version":`}) { return }

		// Pre-compile jq with vars -> miss, then query -> hit!
		if !check_rpc(ctx, fd, &rbuf, `{"id":1,"op":"compile","kind":"jq","source":".a + $x","opts":{"vars":["x"]}}`, {`"ok":true`, `"cached":false`, `"key":"`}) { return }
		if !check_rpc(ctx, fd, &rbuf, `{"id":2,"op":"query","lang":"jq","filter":".a + $x","vars":{"x":5},"data":{"a":10}}`, {`"ok":true`, `"results":[15]`, `"cached":true`}) { return }

		// Pre-compile jsonpath -> miss (cache now full: 2 entries: jq, jsonpath)
		if !check_rpc(ctx, fd, &rbuf, `{"id":3,"op":"compile","kind":"jsonpath","source":"$.a"}`, {`"ok":true`, `"cached":false`}) { return }
		// Touch jq again so jsonpath becomes LRU!
		if !check_rpc(ctx, fd, &rbuf, `{"id":4,"op":"query","lang":"jq","filter":".a + $x","vars":{"x":1},"data":{"a":2}}`, {`"results":[3]`, `"cached":true`}) { return }

		// Compile sql -> evicts jsonpath (LRU), keeps jq!
		if !check_rpc(ctx, fd, &rbuf, `{"id":5,"op":"compile","kind":"sql","source":"SELECT a FROM _"}`, {`"ok":true`, `"cached":false`}) { return }
		// jq should still be cached!
		if !check_rpc(ctx, fd, &rbuf, `{"id":6,"op":"query","lang":"jq","filter":".a + $x","vars":{"x":2},"data":{"a":3}}`, {`"results":[5]`, `"cached":true`}) { return }
		// jsonpath was evicted so it misses now!
		if !check_rpc(ctx, fd, &rbuf, `{"id":7,"op":"query","lang":"jsonpath","filter":"$.a","data":{"a":99}}`, {`"results":[99]`, `"cached":false`}) { return }

		// Stats should report entries=2, max=2, evictions>=2, hits>=3.
		if !check_rpc(ctx, fd, &rbuf, `{"id":8,"op":"stats"}`, {`"entries":2`, `"max":2`, `"evictions":2`, `"active_conns":1`}) { return }

		cli.serve_request_stop()
	})
	testing.expect_value(t, code, 0)

	// Verify --max-cache 0 disables caching completely.
	code0 := run_serve_live(t, {"serve", "--socket", sock_path, "--max-cache", "0"}, sock_path, dir, proc(ctx: ^Serve_Driver_Ctx) {
		fd := unix_connect(ctx.sock_path)
		if fd < 0 { serve_fail(ctx, "connect failed"); return }
		defer posix.close(fd)
		rbuf := make([dynamic]u8, ctx.alloc)
		defer delete(rbuf)

		r1, ok1 := sock_rpc(fd, &rbuf, `{"op":"query","lang":"jq","filter":".a","data":{"a":1}}`, ctx.alloc)
		defer delete(r1, ctx.alloc)
		r2, ok2 := sock_rpc(fd, &rbuf, `{"op":"query","lang":"jq","filter":".a","data":{"a":2}}`, ctx.alloc)
		defer delete(r2, ctx.alloc)
		rs, oks := sock_rpc(fd, &rbuf, `{"op":"stats"}`, ctx.alloc)
		defer delete(rs, ctx.alloc)
		if !ok1 || !ok2 || !oks || !strings.contains(r1, `"cached":false`) || !strings.contains(r2, `"cached":false`) || !strings.contains(rs, `"entries":0,"max":0`) {
			serve_fail(ctx, "max-cache=0 did not disable caching")
			return
		}
		cli.serve_request_stop()
	})
	testing.expect_value(t, code0, 0)
}

@(test)
serve_query_streaming_formats_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	code := run_serve_live(t, {"serve", "--socket", sock_path}, sock_path, dir, proc(ctx: ^Serve_Driver_Ctx) {
		fd := unix_connect(ctx.sock_path)
		if fd < 0 { serve_fail(ctx, "connect failed"); return }
		defer posix.close(fd)
		rbuf := make([dynamic]u8, ctx.alloc)
		defer delete(rbuf)

		// 1. Streaming multi-item framing (`stream: true`)
		if !sock_send_all(fd, transmute([]u8)string(`{"id":"s1","op":"query","lang":"jq","filter":".[]","data":[10,20,30],"stream":true}` + "\n")) {
			serve_fail(ctx, "send stream failed"); return
		}
		l1, ok1 := sock_read_line(fd, &rbuf, 4000, ctx.alloc); defer delete(l1, ctx.alloc)
		l2, ok2 := sock_read_line(fd, &rbuf, 4000, ctx.alloc); defer delete(l2, ctx.alloc)
		l3, ok3 := sock_read_line(fd, &rbuf, 4000, ctx.alloc); defer delete(l3, ctx.alloc)
		l4, ok4 := sock_read_line(fd, &rbuf, 4000, ctx.alloc); defer delete(l4, ctx.alloc)
		if !ok1 || !ok2 || !ok3 || !ok4 ||
		   l1 != `{"id":"s1","event":"item","value":10}` ||
		   l2 != `{"id":"s1","event":"item","value":20}` ||
		   l3 != `{"id":"s1","event":"item","value":30}` ||
		   !strings.contains(l4, `"id":"s1","ok":true,"done":true,"count":3`) {
			serve_fail(ctx, fmt.aprintf("bad stream frames: %q | %q | %q | %q", l1, l2, l3, l4, allocator = ctx.alloc))
			return
		}

		// 2. SQL query over inline JSON array
		r_sql, ok_sql := sock_rpc(fd, &rbuf, `{"id":2,"op":"query","lang":"sql","filter":"SELECT dept, SUM(n) AS total FROM _ GROUP BY dept ORDER BY dept","data":[{"dept":"a","n":2},{"dept":"b","n":5},{"dept":"a","n":3}]}`, ctx.alloc)
		defer delete(r_sql, ctx.alloc)
		if !ok_sql || !strings.contains(r_sql, `"results":[{"dept":"a","total":5},{"dept":"b","total":5}]`) {
			serve_fail(ctx, fmt.aprintf("bad sql result: %s", r_sql, allocator = ctx.alloc)); return
		}

		// 3. Query with non-JSON `from` (YAML) and non-JSON `to` (YAML)
		r_yaml, ok_yaml := sock_rpc(fd, &rbuf, `{"id":3,"op":"query","lang":"jq","filter":"{x: .a}","from":"yaml","to":"yaml","data":"a: 42\n"}`, ctx.alloc)
		defer delete(r_yaml, ctx.alloc)
		if !ok_yaml || !strings.contains(r_yaml, `"ok":true,"output":"x: 42\n"`) {
			serve_fail(ctx, fmt.aprintf("bad yaml query: %s", r_yaml, allocator = ctx.alloc)); return
		}

		// 4. Error recovery on the SAME persistent connection
		Err_Case :: struct { req, want_code: string }
		err_cases := [?]Err_Case{
			{`{bad json`, `"code":"INVALID_JSON"`},
			{`{"id":10,"op":"nope"}`, `"code":"UNKNOWN_OP"`},
			{`{"id":11,"op":"ping","bogus":1}`, `"code":"INVALID_REQUEST"`},
			{`{"id":12,"op":"query","lang":"jq","filter":". [","data":1}`, `"code":"COMPILE_ERROR"`},
			{`{"id":13,"op":"query","lang":"jq","filter":"error(\"boom\")","data":1}`, `"code":"RUNTIME_ERROR"`},
			{`{"id":14,"op":"query","lang":"jq","filter":".","from":"notafmt","data":"x"}`, `"code":"UNSUPPORTED_FORMAT"`},
		}
		for ec in err_cases {
			re, oke := sock_rpc(fd, &rbuf, ec.req, ctx.alloc)
			defer delete(re, ctx.alloc)
			if !oke || !strings.contains(re, `"ok":false`) || !strings.contains(re, ec.want_code) {
				serve_fail(ctx, fmt.aprintf("err case %s got %s want %s", ec.req, re, ec.want_code, allocator = ctx.alloc))
				return
			}
		}

		// Connection is still alive and healthy after all errors!
		rp, okp := sock_rpc(fd, &rbuf, `{"id":"alive","op":"ping"}`, ctx.alloc)
		defer delete(rp, ctx.alloc)
		if !okp || !strings.contains(rp, `"id":"alive","ok":true`) {
			serve_fail(ctx, "connection did not recover after errors")
			return
		}

		cli.serve_request_stop()
	})
	testing.expect_value(t, code, 0)
}

@(test)
serve_check_and_convert_fmt :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	code := run_serve_live(t, {"serve", "--socket", sock_path}, sock_path, dir, proc(ctx: ^Serve_Driver_Ctx) {
		fd := unix_connect(ctx.sock_path)
		if fd < 0 { serve_fail(ctx, "connect failed"); return }
		defer posix.close(fd)
		rbuf := make([dynamic]u8, ctx.alloc)
		defer delete(rbuf)

		// 1. JSON Schema valid (miss) -> invalid (hit)
		r1, ok1 := sock_rpc(fd, &rbuf, `{"id":1,"op":"check","schema":{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}},"data":{"id":7}}`, ctx.alloc)
		defer delete(r1, ctx.alloc)
		if !ok1 || !strings.contains(r1, `"valid":true`) || !strings.contains(r1, `"cached":false`) {
			serve_fail(ctx, fmt.aprintf("check valid failed: %s", r1, allocator = ctx.alloc)); return
		}
		r2, ok2 := sock_rpc(fd, &rbuf, `{"id":2,"op":"check","schema":{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}},"data":{"id":"nope"}}`, ctx.alloc)
		defer delete(r2, ctx.alloc)
		if !ok2 || !strings.contains(r2, `"valid":false`) || !strings.contains(r2, `"cached":true`) || !strings.contains(r2, `"/id"`) {
			serve_fail(ctx, fmt.aprintf("check invalid failed: %s", r2, allocator = ctx.alloc)); return
		}

		// 2. SQL DDL schema check
		r3, ok3 := sock_rpc(fd, &rbuf, `{"id":3,"op":"check","schema_format":"ddl","schema":"CREATE TABLE users (id INT NOT NULL, name TEXT NOT NULL);","data":{"id":1,"name":"ada"}}`, ctx.alloc)
		defer delete(r3, ctx.alloc)
		if !ok3 || !strings.contains(r3, `"valid":true`) {
			serve_fail(ctx, fmt.aprintf("check ddl valid failed: %s", r3, allocator = ctx.alloc)); return
		}
		r4, ok4 := sock_rpc(fd, &rbuf, `{"id":4,"op":"check","schema_format":"ddl","schema":"CREATE TABLE users (id INT NOT NULL, name TEXT NOT NULL);","data":{"id":"bad"}}`, ctx.alloc)
		defer delete(r4, ctx.alloc)
		if !ok4 || !strings.contains(r4, `"valid":false`) || !strings.contains(r4, `"cached":true`) {
			serve_fail(ctx, fmt.aprintf("check ddl invalid failed: %s", r4, allocator = ctx.alloc)); return
		}

		// 3. XSD schema check over XML
		xsd_schema := `<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"><xs:element name=\"item\" type=\"xs:integer\"/></xs:schema>`
		req5 := fmt.aprintf(`{{"id":5,"op":"check","schema_format":"xsd","schema":"%s","from":"xml","data":"<item>42</item>"}}`, xsd_schema, allocator = ctx.alloc)
		defer delete(req5, ctx.alloc)
		r5, ok5 := sock_rpc(fd, &rbuf, req5, ctx.alloc)
		defer delete(r5, ctx.alloc)
		if !ok5 || !strings.contains(r5, `"valid":true`) {
			serve_fail(ctx, fmt.aprintf("check xsd valid failed: %s", r5, allocator = ctx.alloc)); return
		}
		req6 := fmt.aprintf(`{{"id":6,"op":"check","schema_format":"xsd","schema":"%s","from":"xml","data":"<item>abc</item>"}}`, xsd_schema, allocator = ctx.alloc)
		defer delete(req6, ctx.alloc)
		r6, ok6 := sock_rpc(fd, &rbuf, req6, ctx.alloc)
		defer delete(r6, ctx.alloc)
		if !ok6 || !strings.contains(r6, `"valid":false`) {
			serve_fail(ctx, fmt.aprintf("check xsd invalid failed: %s", r6, allocator = ctx.alloc)); return
		}

		// 3b. DTD schema check over XML
		dtd_schema := `<!ELEMENT root (item+)><!ELEMENT item (#PCDATA)>`
		req_dtd_ok := fmt.aprintf(`{{"id":61,"op":"check","schema_format":"dtd","schema":"%s","from":"xml","data":"<root><item>a</item></root>"}}`, dtd_schema, allocator = ctx.alloc)
		defer delete(req_dtd_ok, ctx.alloc)
		r_dtd_ok, ok_dtd_ok := sock_rpc(fd, &rbuf, req_dtd_ok, ctx.alloc)
		defer delete(r_dtd_ok, ctx.alloc)
		if !ok_dtd_ok || !strings.contains(r_dtd_ok, `"valid":true`) {
			serve_fail(ctx, fmt.aprintf("check dtd valid failed: %s", r_dtd_ok, allocator = ctx.alloc)); return
		}
		req_dtd_bad := fmt.aprintf(`{{"id":62,"op":"check","schema_format":"dtd","schema":"%s","from":"xml","data":"<root/>"}}`, dtd_schema, allocator = ctx.alloc)
		defer delete(req_dtd_bad, ctx.alloc)
		r_dtd_bad, ok_dtd_bad := sock_rpc(fd, &rbuf, req_dtd_bad, ctx.alloc)
		defer delete(r_dtd_bad, ctx.alloc)
		if !ok_dtd_bad || !strings.contains(r_dtd_bad, `"valid":false`) {
			serve_fail(ctx, fmt.aprintf("check dtd invalid failed: %s", r_dtd_bad, allocator = ctx.alloc)); return
		}

		// 4. Duplicate key refusal (`dups: "refuse"`)
		r7, ok7 := sock_rpc(fd, &rbuf, `{"id":7,"op":"check","from":"json","dups":"refuse","data":"{\"a\":1,\"a\":2}"}`, ctx.alloc)
		defer delete(r7, ctx.alloc)
		if !ok7 || !strings.contains(r7, `"ok":false`) || !strings.contains(r7, `"code":"PARSE_ERROR"`) {
			serve_fail(ctx, fmt.aprintf("check dups refuse failed: %s", r7, allocator = ctx.alloc)); return
		}

		// 5. `convert` and `fmt`
		r8, ok8 := sock_rpc(fd, &rbuf, `{"id":8,"op":"convert","from":"yaml","to":"json","data":"b: 1\na: 2\n","compact":true,"sort_keys":true}`, ctx.alloc)
		defer delete(r8, ctx.alloc)
		if !ok8 || !strings.contains(r8, `"output":"{\"a\":2,\"b\":1}"`) {
			serve_fail(ctx, fmt.aprintf("convert yaml->json failed: %s", r8, allocator = ctx.alloc)); return
		}
		r9, ok9 := sock_rpc(fd, &rbuf, `{"id":9,"op":"fmt","data":"{\"b\":1,\"a\":2}","indent":2,"sort_keys":true}`, ctx.alloc)
		defer delete(r9, ctx.alloc)
		if !ok9 || !strings.contains(r9, `"ok":true,"output":"{\n  \"a\": 2,\n  \"b\": 1\n}"`) {
			serve_fail(ctx, fmt.aprintf("fmt json failed: %s", r9, allocator = ctx.alloc)); return
		}

		cli.serve_request_stop()
	})
	testing.expect_value(t, code, 0)
}

@(test)
serve_budgets_request_cap_and_allow_files :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	outer_dir := make_tmp_dir(t); defer drop_tmp_dir(outer_dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	// Prepare files inside `dir` (allowed when `--allow-files`) and `outer_dir` (must always be denied).
	p_data := write_tmp_file(t, dir, "data.json", transmute([]u8)string(`{"v":123}`)); defer delete(p_data)
	p_sub := write_tmp_file(t, dir, "sub.json", transmute([]u8)string(`{"type":"integer"}`)); defer delete(p_sub)
	p_mod := write_tmp_file(t, dir, "mod.jq", transmute([]u8)string(`def inc: . + 1;`)); defer delete(p_mod)
	p_out := write_tmp_file(t, outer_dir, "secret.json", transmute([]u8)string(`{"secret":1}`)); defer delete(p_out)

	// 1. Default strict mode (no --allow-files) + tight budgets + max-request-bytes cap.
	code1 := run_serve_live(
		t,
		{"serve", "--socket", sock_path, "--max-steps", "40", "--max-nodes", "20", "--max-request-bytes", "200"},
		sock_path,
		dir,
		proc(ctx: ^Serve_Driver_Ctx) {
			fd := unix_connect(ctx.sock_path)
			if fd < 0 { serve_fail(ctx, "connect failed"); return }
			defer posix.close(fd)
			rbuf := make([dynamic]u8, ctx.alloc)
			defer delete(rbuf)

			// Client tries to override max_steps higher than server cap (40) -> clamped to 40 -> BUDGET_EXCEEDED!
			r1, ok1 := sock_rpc(fd, &rbuf, `{"id":1,"op":"query","lang":"jq","filter":"[range(1000)]","data":null,"budget":{"max_steps":999999}}`, ctx.alloc)
			defer delete(r1, ctx.alloc)
			if !ok1 || !strings.contains(r1, `"code":"BUDGET_EXCEEDED"`) {
				serve_fail(ctx, fmt.aprintf("expected BUDGET_EXCEEDED for clamped max_steps, got: %s", r1, allocator = ctx.alloc)); return
			}

			// Exceeding max_nodes cap
			r2, ok2 := sock_rpc(fd, &rbuf, `{"id":2,"op":"query","lang":"jq","filter":".","data":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22]}`, ctx.alloc)
			defer delete(r2, ctx.alloc)
			if !ok2 || !strings.contains(r2, `"code":"BUDGET_EXCEEDED"`) {
				serve_fail(ctx, fmt.aprintf("expected BUDGET_EXCEEDED for max_nodes, got: %s", r2, allocator = ctx.alloc)); return
			}

			// Tighter per-request max_memory budget triggers BUDGET_EXCEEDED
			r2m, ok2m := sock_rpc(fd, &rbuf, `{"id":21,"op":"query","lang":"jq","filter":"\"abcdef\" * 2000","data":null,"budget":{"max_memory":2048}}`, ctx.alloc)
			defer delete(r2m, ctx.alloc)
			if !ok2m || !strings.contains(r2m, `"code":"BUDGET_EXCEEDED"`) {
				serve_fail(ctx, fmt.aprintf("expected BUDGET_EXCEEDED for max_memory, got: %s", r2m, allocator = ctx.alloc)); return
			}

			// Default --allow-files=false denies: file path, jq import, external $ref, SQL file URI.
			r3, ok3 := sock_rpc(fd, &rbuf, `{"id":3,"op":"query","lang":"jq","filter":".","file":"data.json"}`, ctx.alloc)
			defer delete(r3, ctx.alloc)
			if !ok3 || !strings.contains(r3, `"code":"FORBIDDEN_IO"`) {
				serve_fail(ctx, fmt.aprintf("expected FORBIDDEN_IO for file, got: %s", r3, allocator = ctx.alloc)); return
			}
			r4, ok4 := sock_rpc(fd, &rbuf, `{"id":4,"op":"query","lang":"jq","filter":"import \"mod\" as m; m::inc","data":1}`, ctx.alloc)
			defer delete(r4, ctx.alloc)
			if !ok4 || !strings.contains(r4, `"code":"FORBIDDEN_IO"`) {
				serve_fail(ctx, fmt.aprintf("expected FORBIDDEN_IO for jq import, got: %s", r4, allocator = ctx.alloc)); return
			}
			r5, ok5 := sock_rpc(fd, &rbuf, `{"id":5,"op":"check","schema":{"$ref":"sub.json"},"data":1}`, ctx.alloc)
			defer delete(r5, ctx.alloc)
			if !ok5 || !strings.contains(r5, `"code":"FORBIDDEN_IO"`) {
				serve_fail(ctx, fmt.aprintf("expected FORBIDDEN_IO for $ref, got: %s", r5, allocator = ctx.alloc)); return
			}
			r6, ok6 := sock_rpc(fd, &rbuf, `{"id":6,"op":"query","lang":"sql","filter":"SELECT * FROM 'data.json'","data":[]}`, ctx.alloc)
			defer delete(r6, ctx.alloc)
			if !ok6 || !strings.contains(r6, `"code":"FORBIDDEN_IO"`) {
				serve_fail(ctx, fmt.aprintf("expected FORBIDDEN_IO for SQL URI, got: %s", r6, allocator = ctx.alloc)); return
			}

			// Oversized request (> 200 bytes) returns REQUEST_TOO_LARGE
			big := strings.repeat("a", 240, ctx.alloc)
			defer delete(big, ctx.alloc)
			big_req := fmt.aprintf(`{{"op":"ping","x":"%s"}}`, big, allocator = ctx.alloc)
			defer delete(big_req, ctx.alloc)
			r7, ok7 := sock_rpc(fd, &rbuf, big_req, ctx.alloc)
			defer delete(r7, ctx.alloc)
			if !ok7 || !strings.contains(r7, `"code":"REQUEST_TOO_LARGE"`) {
				serve_fail(ctx, fmt.aprintf("expected REQUEST_TOO_LARGE, got: %s", r7, allocator = ctx.alloc)); return
			}

			cli.serve_request_stop()
		},
	)
	testing.expect_value(t, code1, 0)

	// 2. Opt-in `--allow-files --schema-ref <dir> -L <dir>` allows contained access and still blocks escapes!
	code2 := run_serve_live(
		t,
		{"serve", "--socket", sock_path, "--allow-files", "--schema-ref", dir, "-L", dir},
		sock_path,
		outer_dir,
		proc(ctx: ^Serve_Driver_Ctx) {
			fd := unix_connect(ctx.sock_path)
			if fd < 0 { serve_fail(ctx, "connect failed"); return }
			defer posix.close(fd)
			rbuf := make([dynamic]u8, ctx.alloc)
			defer delete(rbuf)

			// Contained data file works
			r1, ok1 := sock_rpc(fd, &rbuf, `{"id":1,"op":"query","lang":"jq","filter":".v","file":"data.json"}`, ctx.alloc)
			defer delete(r1, ctx.alloc)
			if !ok1 || !strings.contains(r1, `"results":[123]`) {
				serve_fail(ctx, fmt.aprintf("contained file query failed: %s", r1, allocator = ctx.alloc)); return
			}
			// Escaping file outside --schema-ref is denied!
			esc_req := fmt.aprintf(`{{"id":2,"op":"query","lang":"jq","filter":".","file":"%s/secret.json"}}`, ctx.dir, allocator = ctx.alloc)
			defer delete(esc_req, ctx.alloc)
			r2, ok2 := sock_rpc(fd, &rbuf, esc_req, ctx.alloc)
			defer delete(r2, ctx.alloc)
			if !ok2 || !strings.contains(r2, `"code":"FORBIDDEN_IO"`) {
				serve_fail(ctx, fmt.aprintf("expected FORBIDDEN_IO for escaping file, got: %s", r2, allocator = ctx.alloc)); return
			}
			// Contained jq module works
			r3, ok3 := sock_rpc(fd, &rbuf, `{"id":3,"op":"query","lang":"jq","filter":"import \"mod\" as m; m::inc","data":41}`, ctx.alloc)
			defer delete(r3, ctx.alloc)
			if !ok3 || !strings.contains(r3, `"results":[42]`) {
				serve_fail(ctx, fmt.aprintf("contained jq import failed: %s", r3, allocator = ctx.alloc)); return
			}
			// Contained schema $ref works
			r4, ok4 := sock_rpc(fd, &rbuf, `{"id":4,"op":"check","schema":{"$ref":"sub.json"},"data":7}`, ctx.alloc)
			defer delete(r4, ctx.alloc)
			if !ok4 || !strings.contains(r4, `"valid":true`) {
				serve_fail(ctx, fmt.aprintf("contained $ref check failed: %s", r4, allocator = ctx.alloc)); return
			}

			cli.serve_request_stop()
		},
	)
	testing.expect_value(t, code2, 0)
}

@(test)
serve_concurrent_clients_and_idle_timeout :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	// 1. Concurrent clients hammering small cache (`--max-cache 3`) to stress refcounted LRU eviction
	//    and shared `^schema.Compiled` lazy regex DFA compilation under TSan & ASan.
	code := run_serve_live(t, {"serve", "--socket", sock_path, "--max-cache", "3", "--max-conns", "8"}, sock_path, dir, proc(ctx: ^Serve_Driver_Ctx) {
		Client_Arg :: struct {
			sock: string,
			id:   int,
			err:  i32,
		}
		N_CLIENTS :: 6
		args: [N_CLIENTS]Client_Arg
		threads: [N_CLIENTS]^thread.Thread
		for i in 0 ..< N_CLIENTS {
			args[i] = {sock = ctx.sock_path, id = i}
			th := thread.create(proc(th: ^thread.Thread) {
				a := (^Client_Arg)(th.data)
				alloc := runtime.heap_allocator()
				context.allocator = alloc
				fd := unix_connect(a.sock)
				if fd < 0 {
					sync.atomic_store(&a.err, 1)
					return
				}
				defer posix.close(fd)
				rbuf := make([dynamic]u8, alloc)
				defer delete(rbuf)

				for iter in 0 ..< 8 {
					// Mix jq, jsonpath, sql, and regex schema checks across different keys to trigger evictions.
					req1 := fmt.aprintf(`{{"id":1,"op":"query","lang":"jq","filter":".a + %d","data":{{"a":%d}}}}`, iter % 4, a.id, allocator = alloc)
					r1, ok1 := sock_rpc(fd, &rbuf, req1, alloc)
					delete(req1, alloc)
					want1 := fmt.aprintf(`"results":[%d]`, a.id + (iter % 4), allocator = alloc)
					good1 := ok1 && strings.contains(r1, want1)
					delete(r1, alloc)
					delete(want1, alloc)
					if !good1 { sync.atomic_store(&a.err, 2); return }

					r2, ok2 := sock_rpc(fd, &rbuf, `{"id":2,"op":"check","schema":{"type":"string","pattern":"^[a-z]+[0-9]+$"},"data":"abc123"}`, alloc)
					good2 := ok2 && strings.contains(r2, `"valid":true`)
					delete(r2, alloc)
					if !good2 { sync.atomic_store(&a.err, 3); return }

					r3, ok3 := sock_rpc(fd, &rbuf, `{"id":3,"op":"query","lang":"sql","filter":"SELECT x FROM _ WHERE x > 1","data":[{"x":1},{"x":5}]}`, alloc)
					good3 := ok3 && strings.contains(r3, `"results":[{"x":5}]`)
					delete(r3, alloc)
					if !good3 { sync.atomic_store(&a.err, 4); return }
				}
			})
			th.data = &args[i]
			threads[i] = th
			thread.start(th)
		}
		for i in 0 ..< N_CLIENTS {
			thread.join(threads[i])
			thread.destroy(threads[i])
			if sync.atomic_load(&args[i].err) != 0 {
				serve_fail(ctx, fmt.aprintf("concurrent client %d failed with code %d", i, args[i].err, allocator = ctx.alloc))
				return
			}
		}
		cli.serve_request_stop()
	})
	testing.expect_value(t, code, 0)

	// 2. `--idle-timeout` shuts server down automatically with exit 0 and unlinks socket.
	{
		sync.mutex_guard(&serve_test_lock)
		cli.serve_reset_stop()
		defer cli.serve_reset_stop()
		ic := cli.run_cli({"serve", "--socket", sock_path, "--idle-timeout", "80"}, nil, Serve_Null_Writer(), Serve_Null_Writer(), false, false, context.allocator)
		testing.expect_value(t, ic, 0)
		cstr, _ := strings.clone_to_cstring(sock_path)
		defer delete(cstr)
		st: posix.stat_t
		testing.expect(t, posix.lstat(cstr, &st) != .OK, "socket should be unlinked after idle timeout")
	}
}

@(test)
serve_modulemeta_and_tight_memory_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	p_mod := write_tmp_file(t, dir, "foo.jq", transmute([]u8)string("module {\"name\":\"foo\"};\ndef inc: . + 1;\n"))
	defer delete(p_mod)

	// 1. Without `--allow-files`: `modulemeta` on a cached jq program must never UAR stack memory,
	//    and tight `budget.max_memory: 64` on `.[] | .a` must cleanly return `BUDGET_EXCEEDED` (no SIGSEGV).
	code1 := run_serve_live(t, {"serve", "--socket", sock_path}, sock_path, dir, proc(ctx: ^Serve_Driver_Ctx) {
		fd := unix_connect(ctx.sock_path)
		if fd < 0 { serve_fail(ctx, "connect failed"); return }
		defer posix.close(fd)
		rbuf := make([dynamic]u8, ctx.alloc)
		defer delete(rbuf)

		// First call compiles & caches `modulemeta`; second hits cache — both must return cleanly without UAR.
		for attempt in 0 ..< 2 {
			r, ok := sock_rpc(fd, &rbuf, `{"id":1,"op":"query","lang":"jq","filter":"modulemeta","data":"foo"}`, ctx.alloc)
			defer delete(r, ctx.alloc)
			if !ok || !strings.contains(r, `"ok":false`) || !strings.contains(r, `"code":"RUNTIME_ERROR"`) {
				serve_fail(ctx, fmt.aprintf("modulemeta (no allow-files) attempt %d got: %s", attempt, r, allocator = ctx.alloc))
				return
			}
		}

		// Tight per-request memory cap (`64` bytes) triggering OOM during `session_init_jq` `clone_body`:
		// must return `BUDGET_EXCEEDED` cleanly without crashing.
		rm, okm := sock_rpc(fd, &rbuf, `{"id":2,"op":"query","lang":"jq","filter":".[] | .a","data":[{"a":1}],"budget":{"max_memory":64}}`, ctx.alloc)
		defer delete(rm, ctx.alloc)
		if !okm || !strings.contains(rm, `"code":"BUDGET_EXCEEDED"`) {
			serve_fail(ctx, fmt.aprintf("tight max_memory=64 expected BUDGET_EXCEEDED, got: %s", rm, allocator = ctx.alloc))
			return
		}

		// Same under streaming mode (`stream: true`) with tight memory cap.
		rms, okms := sock_rpc(fd, &rbuf, `{"id":3,"op":"query","lang":"jq","filter":".[] | .a","data":[{"a":1}],"stream":true,"budget":{"max_memory":64}}`, ctx.alloc)
		defer delete(rms, ctx.alloc)
		if !okms || !strings.contains(rms, `"code":"BUDGET_EXCEEDED"`) {
			serve_fail(ctx, fmt.aprintf("streaming tight max_memory=64 expected BUDGET_EXCEEDED, got: %s", rms, allocator = ctx.alloc))
			return
		}

		cli.serve_request_stop()
	})
	testing.expect_value(t, code1, 0)

	// 2. With `--allow-files`: concurrent `modulemeta` across multiple workers hitting the SAME cached `jq.Program`
	//    must succeed with zero UAR and zero TSan data races.
	code2 := run_serve_live(t, {"serve", "--socket", sock_path, "--allow-files", "--schema-ref", dir, "-L", dir}, sock_path, dir, proc(ctx: ^Serve_Driver_Ctx) {
		Client_Arg :: struct { sock: string, err: i32 }
		N :: 4
		args: [N]Client_Arg
		threads: [N]^thread.Thread
		for i in 0 ..< N {
			args[i] = {sock = ctx.sock_path}
			th := thread.create(proc(th: ^thread.Thread) {
				a := (^Client_Arg)(th.data)
				alloc := runtime.heap_allocator()
				context.allocator = alloc
				fd := unix_connect(a.sock)
				if fd < 0 { sync.atomic_store(&a.err, 1); return }
				defer posix.close(fd)
				rbuf := make([dynamic]u8, alloc)
				defer delete(rbuf)
				for _ in 0 ..< 5 {
					r, ok := sock_rpc(fd, &rbuf, `{"id":1,"op":"query","lang":"jq","filter":"modulemeta","data":"foo"}`, alloc)
					good := ok && strings.contains(r, `"ok":true`) && strings.contains(r, `"name":"foo"`)
					delete(r, alloc)
					if !good { sync.atomic_store(&a.err, 2); return }
				}
			})
			th.data = &args[i]
			threads[i] = th
			thread.start(th)
		}
		for i in 0 ..< N {
			thread.join(threads[i])
			thread.destroy(threads[i])
			if sync.atomic_load(&args[i].err) != 0 {
				serve_fail(ctx, fmt.aprintf("concurrent modulemeta client %d failed (%d)", i, args[i].err, allocator = ctx.alloc))
				return
			}
		}
		cli.serve_request_stop()
	})
	testing.expect_value(t, code2, 0)
}

@(test)
serve_fifo_budgeted_file_framing_and_config_regressions :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	// Create a named FIFO (must fail immediately with FORBIDDEN_IO without blocking!)
	fifo_path := join_path(t, dir, "pipe.fifo"); defer delete(fifo_path)
	cfifo, _ := strings.clone_to_cstring(fifo_path); defer delete(cfifo)
	testing.expect(t, posix.mkfifo(cfifo, {.IRUSR, .IWUSR}) == .OK, "mkfifo failed")

	// Create a regular file larger than per-request `max_memory: 256`
	z1024 := strings.repeat("z", 1024); defer delete(z1024)
	big_json_body := strings.concatenate({`{"x":"`, z1024, `"}`})
	defer delete(big_json_body)
	p_big := write_tmp_file(t, dir, "big.json", transmute([]u8)big_json_body); defer delete(p_big)
	p_small := write_tmp_file(t, dir, "small.json", transmute([]u8)string(`{"a":1}`)); defer delete(p_small)

	// Create a `stury.toml` enabling `[check] format_assert = true` to verify config propagation to `serve`.
	p_cfg := write_tmp_file(t, dir, "stury.toml", transmute([]u8)string("version = 1\n[check]\nformat_assert = true\n"))
	defer delete(p_cfg)

	code := run_serve_live(
		t,
		{"serve", "--socket", sock_path, "--allow-files", "--schema-ref", dir, "--config", p_cfg},
		sock_path,
		dir,
		proc(ctx: ^Serve_Driver_Ctx) {
			fd := unix_connect(ctx.sock_path)
			if fd < 0 { serve_fail(ctx, "connect failed"); return }
			defer posix.close(fd)
			rbuf := make([dynamic]u8, ctx.alloc)
			defer delete(rbuf)

			// 1. FIFO under `--allow-files` must return FORBIDDEN_IO immediately (no blocking open!)
			r1, ok1 := sock_rpc(fd, &rbuf, `{"id":1,"op":"query","lang":"jq","filter":".","file":"pipe.fifo"}`, ctx.alloc)
			defer delete(r1, ctx.alloc)
			if !ok1 || !strings.contains(r1, `"code":"FORBIDDEN_IO"`) {
				serve_fail(ctx, fmt.aprintf("expected FORBIDDEN_IO on FIFO, got: %s", r1, allocator = ctx.alloc)); return
			}

			// 2. Large regular file exceeding `budget.max_memory` returns BUDGET_EXCEEDED
			r2, ok2 := sock_rpc(fd, &rbuf, `{"id":2,"op":"query","lang":"jq","filter":".","file":"big.json","budget":{"max_memory":256}}`, ctx.alloc)
			defer delete(r2, ctx.alloc)
			if !ok2 || !strings.contains(r2, `"code":"BUDGET_EXCEEDED"`) {
				serve_fail(ctx, fmt.aprintf("expected BUDGET_EXCEEDED on big file, got: %s", r2, allocator = ctx.alloc)); return
			}

			// 3. SQL file URI sources rejected even with `--allow-files`
			r3, ok3 := sock_rpc(fd, &rbuf, `{"id":3,"op":"query","lang":"sql","filter":"SELECT * FROM 'small.json'","data":[]}`, ctx.alloc)
			defer delete(r3, ctx.alloc)
			if !ok3 || !strings.contains(r3, `"code":"FORBIDDEN_IO"`) {
				serve_fail(ctx, fmt.aprintf("expected FORBIDDEN_IO on SQL file URI, got: %s", r3, allocator = ctx.alloc)); return
			}

			// 4. Streaming non-JSON format error (TOML refuses bare scalar) -> RUNTIME_ERROR (not BUDGET_EXCEEDED)
			r4, ok4 := sock_rpc(fd, &rbuf, `{"id":4,"op":"query","lang":"jq","filter":".","to":"toml","stream":true,"data":1}`, ctx.alloc)
			defer delete(r4, ctx.alloc)
			if !ok4 || !strings.contains(r4, `"code":"RUNTIME_ERROR"`) {
				serve_fail(ctx, fmt.aprintf("expected RUNTIME_ERROR on streaming TOML scalar, got: %s", r4, allocator = ctx.alloc)); return
			}

			// 5. Framed `from: "ndjson"` cleanly rejected with UNSUPPORTED_FORMAT in `check` and `convert`
			r5, ok5 := sock_rpc(fd, &rbuf, `{"id":5,"op":"check","from":"ndjson","data":"{\"a\":1}\n"}`, ctx.alloc)
			defer delete(r5, ctx.alloc)
			if !ok5 || !strings.contains(r5, `"code":"UNSUPPORTED_FORMAT"`) {
				serve_fail(ctx, fmt.aprintf("expected UNSUPPORTED_FORMAT on framed check, got: %s", r5, allocator = ctx.alloc)); return
			}
			r6, ok6 := sock_rpc(fd, &rbuf, `{"id":6,"op":"convert","from":"ndjson","to":"json","data":"{\"a\":1}\n"}`, ctx.alloc)
			defer delete(r6, ctx.alloc)
			if !ok6 || !strings.contains(r6, `"code":"UNSUPPORTED_FORMAT"`) {
				serve_fail(ctx, fmt.aprintf("expected UNSUPPORTED_FORMAT on framed convert, got: %s", r6, allocator = ctx.alloc)); return
			}

			// 6. `[check] format_assert = true` from `stury.toml` applied to `serve`
			r7, ok7 := sock_rpc(fd, &rbuf, `{"id":7,"op":"check","schema":{"type":"string","format":"email"},"data":"not-an-email"}`, ctx.alloc)
			defer delete(r7, ctx.alloc)
			if !ok7 || !strings.contains(r7, `"valid":false`) {
				serve_fail(ctx, fmt.aprintf("expected format_assert=true from config to reject bad email, got: %s", r7, allocator = ctx.alloc)); return
			}

			cli.serve_request_stop()
		},
	)
	testing.expect_value(t, code, 0)
}

@(test)
serve_xlsx_ods_convert_and_check :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, owned_in_tmp := make_test_sock_path(t, dir)
	defer {
		if owned_in_tmp { os.remove(sock_path) }
		delete(sock_path)
	}

	src_json := write_tmp_file(t, dir, "rows.json", transmute([]u8)string(`[{"id":1,"city":"Prague"}]`))
	defer delete(src_json)

	rx := invoke({"fmt", "--to", "xlsx", src_json}); defer run_out_destroy(&rx)
	testing.expectf(t, rx.code == 0, "fmt xlsx: %s", rx.stderr)
	p_xlsx := write_tmp_file(t, dir, "rows.xlsx", transmute([]u8)rx.stdout); defer delete(p_xlsx)

	ro := invoke({"fmt", "--to", "ods", src_json}); defer run_out_destroy(&ro)
	testing.expectf(t, ro.code == 0, "fmt ods: %s", ro.stderr)
	p_ods := write_tmp_file(t, dir, "rows.ods", transmute([]u8)ro.stdout); defer delete(p_ods)

	code := run_serve_live(
		t,
		{"serve", "--socket", sock_path, "--allow-files", "--schema-ref", dir},
		sock_path,
		dir,
		proc(ctx: ^Serve_Driver_Ctx) {
			fd := unix_connect(ctx.sock_path)
			if fd < 0 { serve_fail(ctx, "connect failed"); return }
			defer posix.close(fd)
			rbuf := make([dynamic]u8, ctx.alloc)
			defer delete(rbuf)

			// 1. `convert` xlsx -> json
			r1, ok1 := sock_rpc(fd, &rbuf, `{"id":1,"op":"convert","from":"xlsx","to":"json","compact":true,"file":"rows.xlsx"}`, ctx.alloc)
			defer delete(r1, ctx.alloc)
			if !ok1 || !strings.contains(r1, `"ok":true`) || !strings.contains(r1, `\"city\":\"Prague\"`) {
				serve_fail(ctx, fmt.aprintf("convert xlsx->json failed: %s", r1, allocator = ctx.alloc)); return
			}

			// 2. `convert` ods -> json
			r2, ok2 := sock_rpc(fd, &rbuf, `{"id":2,"op":"convert","from":"ods","to":"json","compact":true,"file":"rows.ods"}`, ctx.alloc)
			defer delete(r2, ctx.alloc)
			if !ok2 || !strings.contains(r2, `"ok":true`) || !strings.contains(r2, `\"city\":\"Prague\"`) {
				serve_fail(ctx, fmt.aprintf("convert ods->json failed: %s", r2, allocator = ctx.alloc)); return
			}

			// 3. `check` on xlsx and ods
			r3, ok3 := sock_rpc(fd, &rbuf, `{"id":3,"op":"check","from":"xlsx","file":"rows.xlsx"}`, ctx.alloc)
			defer delete(r3, ctx.alloc)
			if !ok3 || !strings.contains(r3, `"valid":true`) {
				serve_fail(ctx, fmt.aprintf("check xlsx failed: %s", r3, allocator = ctx.alloc)); return
			}
			r4, ok4 := sock_rpc(fd, &rbuf, `{"id":4,"op":"check","from":"ods","file":"rows.ods"}`, ctx.alloc)
			defer delete(r4, ctx.alloc)
			if !ok4 || !strings.contains(r4, `"valid":true`) {
				serve_fail(ctx, fmt.aprintf("check ods failed: %s", r4, allocator = ctx.alloc)); return
			}

			// 4. `fmt` on binary xlsx cleanly refuses binary NDJSON output
			r5, ok5 := sock_rpc(fd, &rbuf, `{"id":5,"op":"fmt","from":"xlsx","file":"rows.xlsx"}`, ctx.alloc)
			defer delete(r5, ctx.alloc)
			if !ok5 || !strings.contains(r5, `"code":"UNSUPPORTED_FORMAT"`) {
				serve_fail(ctx, fmt.aprintf("fmt xlsx expected UNSUPPORTED_FORMAT, got: %s", r5, allocator = ctx.alloc)); return
			}

			cli.serve_request_stop()
		},
	)
	testing.expect_value(t, code, 0)
}

@(test)
serve_stream_ndjson_mode_and_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, owned_tmp := make_test_sock_path(t, dir)
	defer {
		if owned_tmp { _ = os.remove(sock_path) }
		delete(sock_path)
	}

	code := run_serve_live(
		t,
		{"serve", "--socket", sock_path},
		sock_path,
		dir,
		proc(ctx: ^Serve_Driver_Ctx) {
			// 1. Socket file permissions must be strictly 0600 (no group/other bits).
			cpath, cerr := strings.clone_to_cstring(ctx.sock_path, ctx.alloc)
			if cerr == nil {
				defer delete(cpath, ctx.alloc)
				st: posix.stat_t
				if posix.stat(cpath, &st) == .OK {
					bad_bits := st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
					if bad_bits != {} {
						serve_fail(ctx, fmt.aprintf("socket permissions too open: %v", st.st_mode, allocator = ctx.alloc))
						cli.serve_request_stop()
						return
					}
				}
			}

			fd := unix_connect(ctx.sock_path)
			if fd < 0 { serve_fail(ctx, "connect failed"); return }
			defer posix.close(fd)
			rbuf := make([dynamic]u8, ctx.alloc)
			defer delete(rbuf)

			// 2. Streaming query with `to: "ndjson"` must emit compact single-line NDJSON (indent=0), not pretty indent=2.
			if !sock_send_all(fd, transmute([]u8)string(`{"id":1,"op":"query","lang":"jq","filter":".","data":{"a":1,"b":2},"to":"ndjson","stream":true}` + "\n")) {
				serve_fail(ctx, "send stream ndjson failed"); return
			}
			ev1, ok1 := sock_read_line(fd, &rbuf, alloc = ctx.alloc)
			defer delete(ev1, ctx.alloc)
			ev2, ok2 := sock_read_line(fd, &rbuf, alloc = ctx.alloc)
			defer delete(ev2, ctx.alloc)
			if !ok1 || !ok2 || !strings.contains(ev1, `"event":"item"`) || strings.contains(ev1, `\n  `) || !strings.contains(ev1, `\"a\":1`) {
				serve_fail(ctx, fmt.aprintf("stream ndjson should be compact, got: %s | %s", ev1, ev2, allocator = ctx.alloc)); return
			}

			// 3. `convert` with compact output under tight `budget.max_memory` should not pre-allocate `len(raw_data)` and falsely fail.
			sb := strings.builder_make(0, 102000, ctx.alloc)
			defer strings.builder_destroy(&sb)
			strings.write_string(&sb, `{"id":2,"op":"convert","from":"json","to":"json","compact":true,"budget":{"max_memory":350000},"data":"{`)
			for _ in 0 ..< 100000 { strings.write_byte(&sb, ' ') }
			strings.write_string(&sb, `\"k\":1}"}`)
			r3, ok3 := sock_rpc(fd, &rbuf, strings.to_string(sb), ctx.alloc)
			defer delete(r3, ctx.alloc)
			if !ok3 || !strings.contains(r3, `"ok":true`) || !strings.contains(r3, `\"k\":1`) {
				serve_fail(ctx, fmt.aprintf("tight-budget compact convert failed: %s", r3, allocator = ctx.alloc)); return
			}

			cli.serve_request_stop()
		},
	)
	testing.expect_value(t, code, 0)
}

@(test)
serve_option_validation_and_ddl_xsd_wiring :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, owned_tmp := make_test_sock_path(t, dir)
	defer {
		if owned_tmp { _ = os.remove(sock_path) }
		delete(sock_path)
	}

	code := run_serve_live(
		t,
		{"serve", "--socket", sock_path},
		sock_path,
		dir,
		proc(ctx: ^Serve_Driver_Ctx) {
			fd := unix_connect(ctx.sock_path)
			if fd < 0 { serve_fail(ctx, "connect failed"); return }
			defer posix.close(fd)
			rbuf := make([dynamic]u8, ctx.alloc)
			defer delete(rbuf)

			expect_err :: proc(ctx: ^Serve_Driver_Ctx, fd: posix.FD, rbuf: ^[dynamic]u8, req, want_code, label: string) -> bool {
				r, ok := sock_rpc(fd, rbuf, req, ctx.alloc)
				defer delete(r, ctx.alloc)
				needle := fmt.tprintf(`"code":"%s"`, want_code)
				if !ok || !strings.contains(r, needle) {
					serve_fail(ctx, fmt.aprintf("%s: expected %s, got: %s", label, want_code, r, allocator = ctx.alloc))
					return false
				}
				return true
			}

			// 1. Syntax-only `check` refuses schema-only options (`draft`, `format_assert`, `max_errors`).
			if !expect_err(ctx, fd, &rbuf, `{"id":1,"op":"check","data":{},"draft":"7"}`, "INVALID_REQUEST", "syntax-only draft") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":2,"op":"check","data":{},"format_assert":true}`, "INVALID_REQUEST", "syntax-only format_assert") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":3,"op":"check","data":{},"max_errors":5}`, "INVALID_REQUEST", "syntax-only max_errors") { return }

			// 2. DDL/XSD/DTD refuse `draft` (and `dups` on `compile`); DTD refuses `format_assert`.
			if !expect_err(ctx, fd, &rbuf, `{"id":4,"op":"compile","kind":"schema","source":"CREATE TABLE t (id INT);","opts":{"schema_format":"ddl","draft":"7"}}`, "INVALID_REQUEST", "ddl compile draft") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":5,"op":"compile","kind":"schema","source":"CREATE TABLE t (id INT);","opts":{"schema_format":"ddl","dups":"refuse"}}`, "INVALID_REQUEST", "ddl compile dups") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":6,"op":"compile","kind":"schema","source":"<!ELEMENT r EMPTY>","opts":{"schema_format":"dtd","format_assert":true}}`, "INVALID_REQUEST", "dtd compile format_assert") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":7,"op":"check","schema":"CREATE TABLE t (id INT);","schema_format":"ddl","draft":"7","data":{"id":1}}`, "INVALID_REQUEST", "ddl check draft") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":8,"op":"check","schema":"<!ELEMENT r EMPTY>","schema_format":"dtd","format_assert":true,"from":"xml","data":"<r/>"}`, "INVALID_REQUEST", "dtd check format_assert") { return }

			// 3. DDL `format_assert` is wired and cache-keyed distinctly (`false` vs `true`).
			{
				r_false, okf := sock_rpc(fd, &rbuf, `{"id":9,"op":"check","schema":"CREATE TABLE t (id UUID NOT NULL);","schema_format":"ddl","format_assert":false,"data":{"id":"not-a-uuid"}}`, ctx.alloc)
				defer delete(r_false, ctx.alloc)
				if !okf || !strings.contains(r_false, `"valid":true`) {
					serve_fail(ctx, fmt.aprintf("ddl format_assert=false expected valid:true, got: %s", r_false, allocator = ctx.alloc)); return
				}
				r_true, okt := sock_rpc(fd, &rbuf, `{"id":10,"op":"check","schema":"CREATE TABLE t (id UUID NOT NULL);","schema_format":"ddl","format_assert":true,"data":{"id":"not-a-uuid"}}`, ctx.alloc)
				defer delete(r_true, ctx.alloc)
				if !okt || !strings.contains(r_true, `"valid":false`) {
					serve_fail(ctx, fmt.aprintf("ddl format_assert=true expected valid:false, got: %s", r_true, allocator = ctx.alloc)); return
				}
			}

			// 4. Empty `"vars": {}` rejected on `jsonpath`, accepted on `sql`.
			if !expect_err(ctx, fd, &rbuf, `{"id":11,"op":"query","lang":"jsonpath","filter":"$","data":1,"vars":{}}`, "INVALID_REQUEST", "jsonpath empty vars") { return }
			{
				r_sql, oks := sock_rpc(fd, &rbuf, `{"id":12,"op":"query","lang":"sql","filter":"SELECT $x AS v","data":[{"a":1}],"vars":{"x":42}}`, ctx.alloc)
				defer delete(r_sql, ctx.alloc)
				if !oks || !strings.contains(r_sql, `"ok":true`) || !strings.contains(r_sql, `"v":42`) {
					serve_fail(ctx, fmt.aprintf("sql vars expected v:42, got: %s", r_sql, allocator = ctx.alloc)); return
				}
			}

			// 5. `convert`/`fmt` layout validation is key-order-independent and rejects incompatible targets.
			{
				r_ok, ok := sock_rpc(fd, &rbuf, `{"id":13,"op":"convert","from":"json","to":"json","tab":true,"indent":-1,"data":{"a":1}}`, ctx.alloc)
				defer delete(r_ok, ctx.alloc)
				if !ok || !strings.contains(r_ok, `"ok":true`) || !strings.contains(r_ok, `\t\"a\": 1`) {
					serve_fail(ctx, fmt.aprintf("tab:true + indent:-1 should succeed with tab indent, got: %s", r_ok, allocator = ctx.alloc)); return
				}
			}
			if !expect_err(ctx, fd, &rbuf, `{"id":14,"op":"convert","from":"json","to":"json","indent":-1,"tab":false,"data":{"a":1}}`, "INVALID_REQUEST", "indent:-1 + tab:false") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":15,"op":"convert","from":"json","to":"json","indent":2,"tab":true,"data":{"a":1}}`, "INVALID_REQUEST", "indent:2 + tab:true") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":16,"op":"convert","from":"json","to":"json","compact":true,"indent":2,"data":{"a":1}}`, "INVALID_REQUEST", "compact + indent") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":17,"op":"convert","from":"json","to":"csv","indent":2,"data":[{"a":1}]}`, "INVALID_REQUEST", "csv + indent") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":18,"op":"convert","from":"json","to":"ndjson","indent":2,"data":{"a":1}}`, "INVALID_REQUEST", "ndjson + indent") { return }
			if !expect_err(ctx, fd, &rbuf, `{"id":19,"op":"convert","from":"json","to":"table","indent":2,"data":[{"a":1}]}`, "INVALID_REQUEST", "table + indent") { return }

			cli.serve_request_stop()
		},
	)
	testing.expect_value(t, code, 0)
}

@(test)
serve_request_timeout_cancels_and_recovers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	code := run_serve_live(
		t,
		{"serve", "--socket", sock_path, "--request-timeout", "50", "--max-steps", "10000000000"},
		sock_path,
		dir,
		proc(ctx: ^Serve_Driver_Ctx) {
			fd := unix_connect(ctx.sock_path)
			if fd < 0 { serve_fail(ctx, "connect failed"); return }
			defer posix.close(fd)
			rbuf := make([dynamic]u8, ctx.alloc)
			defer delete(rbuf)

			// 1. Runaway jq loop must be interrupted by --request-timeout with code TIMEOUT.
			r_to, ok1 := sock_rpc(fd, &rbuf, `{"id":1,"op":"query","lang":"jq","filter":"until(. < 0; . + 1)","data":0}`, ctx.alloc)
			defer delete(r_to, ctx.alloc)
			if !ok1 || !strings.contains(r_to, `"code":"TIMEOUT"`) {
				serve_fail(ctx, fmt.aprintf("expected TIMEOUT for runaway query, got: %s", r_to, allocator = ctx.alloc))
				return
			}

			// 2. Subsequent normal query on the exact same persistent connection must succeed cleanly (no stale timeout).
			r_ok, ok2 := sock_rpc(fd, &rbuf, `{"id":2,"op":"query","lang":"jq","filter":". + 1","data":41}`, ctx.alloc)
			defer delete(r_ok, ctx.alloc)
			if !ok2 || !strings.contains(r_ok, `"ok":true`) || !strings.contains(r_ok, `42`) {
				serve_fail(ctx, fmt.aprintf("expected clean recovery after timeout, got: %s", r_ok, allocator = ctx.alloc))
				return
			}

			cli.serve_request_stop()
		},
	)
	testing.expect_value(t, code, 0)
}

@(test)
serve_rejects_duplicate_request_fields :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, owned_tmp := make_test_sock_path(t, dir)
	defer {
		if owned_tmp { _ = os.remove(sock_path) }
		delete(sock_path)
	}

	code := run_serve_live(
		t,
		{"serve", "--socket", sock_path},
		sock_path,
		dir,
		proc(ctx: ^Serve_Driver_Ctx) {
			defer cli.serve_request_stop()

			fd := unix_connect(ctx.sock_path)
			if fd < 0 { serve_fail(ctx, "failed to connect to serve socket"); return }
			defer posix.close(fd)
			rbuf := make([dynamic]u8, ctx.alloc)
			defer delete(rbuf)

			Case :: struct {
				label: string,
				req:   string,
				want:  string,
			}
			cases := [?]Case{
				{"dup id", `{"id":1,"id":2,"op":"ping"}`, `"duplicate field \"id\""`},
				{"dup op", `{"id":2,"op":"ping","op":"stats"}`, `"duplicate field \"op\""`},
				{"dup query filter", `{"id":3,"op":"query","lang":"jq","filter":".a","filter":".b","data":{"a":1,"b":2}}`, `"duplicate field \"filter\""`},
				{"dup check data", `{"id":4,"op":"check","data":{},"data":{"a":1}}`, `"duplicate field \"data\""`},
				{"dup convert to", `{"id":5,"op":"convert","to":"yaml","to":"toml","data":{"a":1}}`, `"duplicate field \"to\""`},
				{"dup compile source", `{"id":6,"op":"compile","kind":"jq","source":".a","source":".b"}`, `"duplicate field \"source\""`},
				{"dup budget field", `{"id":7,"op":"query","lang":"jq","filter":".","data":{},"budget":{"max_steps":10,"max_steps":20}}`, `"duplicate budget field \"max_steps\""`},
				{"dup compile jq opts.vars", `{"id":8,"op":"compile","kind":"jq","source":"$x","opts":{"vars":["x"],"vars":["y"]}}`, `"duplicate option \"vars\""`},
				{"dup compile schema opts.draft", `{"id":9,"op":"compile","kind":"schema","source":{},"opts":{"draft":"7","draft":"2020-12"}}`, `"duplicate compile option \"draft\""`},
				{"dup query vars", `{"id":10,"op":"query","lang":"jq","filter":"$x","data":{},"vars":{"x":1,"x":2}}`, `"duplicate variable name in \"vars\""`},
			}
			for c in cases {
				resp, ok := sock_rpc(fd, &rbuf, c.req, ctx.alloc)
				defer delete(resp, ctx.alloc)
				if !ok || !strings.contains(resp, `"code":"INVALID_REQUEST"`) || !strings.contains(resp, c.want) {
					serve_fail(ctx, fmt.aprintf("%s: expected INVALID_REQUEST containing %s, got: %s", c.label, c.want, resp, allocator = ctx.alloc))
					return
				}
			}

			// Inline `data` duplicate keys must still be preserved so per-request `dups` policy works.
			{
				resp, ok := sock_rpc(fd, &rbuf, `{"id":11,"op":"check","dups":"refuse","data":{"a":1,"a":2}}`, ctx.alloc)
				defer delete(resp, ctx.alloc)
				if !ok || !strings.contains(resp, `"code":"PARSE_ERROR"`) {
					serve_fail(ctx, fmt.aprintf("inline data dups refuse: expected PARSE_ERROR, got: %s", resp, allocator = ctx.alloc))
					return
				}
			}
			{
				resp, ok := sock_rpc(fd, &rbuf, `{"id":12,"op":"query","lang":"jq","filter":".a","dups":"first","data":{"a":1,"a":2}}`, ctx.alloc)
				defer delete(resp, ctx.alloc)
				if !ok || !strings.contains(resp, `"results":[1]`) {
					serve_fail(ctx, fmt.aprintf("inline data dups first: expected results:[1], got: %s", resp, allocator = ctx.alloc))
					return
				}
			}
		},
	)
	testing.expect_value(t, code, 0)
}

@(test)
serve_default_safety_ceilings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, owned_tmp := make_test_sock_path(t, dir)
	defer {
		if owned_tmp { _ = os.remove(sock_path) }
		delete(sock_path)
	}

	// Disable wall-clock request timeout so ASan/TSan instrumentation cannot hit TIMEOUT before the default 10M step budget fires.
	code := run_serve_live(
		t,
		{"serve", "--socket", sock_path, "--request-timeout", "0"},
		sock_path,
		dir,
		proc(ctx: ^Serve_Driver_Ctx) {
			defer cli.serve_request_stop()

			fd := unix_connect(ctx.sock_path)
			if fd < 0 { serve_fail(ctx, "failed to connect to serve socket"); return }
			defer posix.close(fd)
			rbuf := make([dynamic]u8, ctx.alloc)
			defer delete(rbuf)

			// 1. Default step ceiling rejects jq infinite/huge step loop with BUDGET_EXCEEDED.
			{
				resp, ok := sock_rpc(fd, &rbuf, `{"id":1,"op":"query","lang":"jq","filter":"until(. > 20000000; . + 1)","data":0}`, ctx.alloc)
				defer delete(resp, ctx.alloc)
				if !ok || !strings.contains(resp, `"code":"BUDGET_EXCEEDED"`) {
					serve_fail(ctx, fmt.aprintf("default step bomb: expected BUDGET_EXCEEDED, got: %s", resp, allocator = ctx.alloc))
					return
				}
			}

			// 2. Default memory ceiling rejects string allocation bomb with BUDGET_EXCEEDED.
			{
				resp, ok := sock_rpc(fd, &rbuf, `{"id":2,"op":"query","lang":"jq","filter":"\"a\" * 400000000","data":null}`, ctx.alloc)
				defer delete(resp, ctx.alloc)
				if !ok || !strings.contains(resp, `"code":"BUDGET_EXCEEDED"`) {
					serve_fail(ctx, fmt.aprintf("default alloc bomb: expected BUDGET_EXCEEDED, got: %s", resp, allocator = ctx.alloc))
					return
				}
			}

			// 3. Default safety ceilings reject low-cardinality SQL join bomb with BUDGET_EXCEEDED.
			{
				sb := strings.builder_make(0, 8192, ctx.alloc)
				defer strings.builder_destroy(&sb)
				strings.write_string(&sb, `{"id":3,"op":"query","lang":"sql","filter":"SELECT a.k FROM _ a JOIN _ b ON a.k = b.k JOIN _ c ON a.k = c.k","data":[`)
				for i in 0 ..< 400 {
					if i > 0 { strings.write_byte(&sb, ',') }
					strings.write_string(&sb, `{"k":1}`)
				}
				strings.write_string(&sb, `]}`)
				resp, ok := sock_rpc(fd, &rbuf, strings.to_string(sb), ctx.alloc)
				defer delete(resp, ctx.alloc)
				if !ok || !strings.contains(resp, `"code":"BUDGET_EXCEEDED"`) {
					serve_fail(ctx, fmt.aprintf("default SQL join bomb: expected BUDGET_EXCEEDED, got: %s", resp, allocator = ctx.alloc))
					return
				}
			}

			// 4. Server stays healthy after rejecting bombs.
			{
				resp, ok := sock_rpc(fd, &rbuf, `{"id":4,"op":"query","lang":"jq","filter":".a + 1","data":{"a":41}}`, ctx.alloc)
				defer delete(resp, ctx.alloc)
				if !ok || !strings.contains(resp, `"results":[42]`) {
					serve_fail(ctx, fmt.aprintf("post-bomb query: expected results:[42], got: %s", resp, allocator = ctx.alloc))
					return
				}
			}
		},
	)
	testing.expect_value(t, code, 0)
}

@(test)
serve_query_output_amplification_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer {
		if tmp_owned {
			cstr, _ := strings.clone_to_cstring(sock_path)
			_ = posix.unlink(cstr)
			delete(cstr)
		}
		delete(sock_path)
	}

	code := run_serve_live(t, {"serve", "--socket", sock_path}, sock_path, dir, proc(ctx: ^Serve_Driver_Ctx) {
		fd := unix_connect(ctx.sock_path)
		if fd < 0 { serve_fail(ctx, "connect failed"); return }
		defer posix.close(fd)
		rbuf := make([dynamic]u8, ctx.alloc)
		defer delete(rbuf)

		// 1. Normal output succeeds.
		r1, ok1 := sock_rpc(fd, &rbuf, `{"id":1,"op":"query","lang":"jq","filter":".a","data":{"a":1}}`, ctx.alloc)
		defer delete(r1, ctx.alloc)
		if !ok1 || !strings.contains(r1, `"ok":true`) || !strings.contains(r1, `"results":[1]`) {
			serve_fail(ctx, fmt.aprintf("normal query failed: %s", r1, allocator = ctx.alloc)); return
		}

		// 2. Moderate streaming still succeeds (items + done terminator).
		if !sock_send_all(fd, transmute([]u8)string(`{"id":"s1","op":"query","lang":"jq","filter":".[]","data":[10,20,30],"stream":true}` + "\n")) {
			serve_fail(ctx, "send stream failed"); return
		}
		for want in ([?]string{
			`{"id":"s1","event":"item","value":10}`,
			`{"id":"s1","event":"item","value":20}`,
			`{"id":"s1","event":"item","value":30}`,
		}) {
			line, okl := sock_read_line(fd, &rbuf, 4000, ctx.alloc); defer delete(line, ctx.alloc)
			if !okl || line != want {
				serve_fail(ctx, fmt.aprintf("bad stream item: %q want %q", line, want, allocator = ctx.alloc)); return
			}
		}
		done, okd := sock_read_line(fd, &rbuf, 4000, ctx.alloc); defer delete(done, ctx.alloc)
		if !okd || !strings.contains(done, `"ok":true,"done":true,"count":3`) {
			serve_fail(ctx, fmt.aprintf("bad stream done: %s", done, allocator = ctx.alloc)); return
		}

		// 3. Legitimate large output from a large input is not rejected: the cap
		// scales with input bytes (100x), so echoing a ~600 KiB array succeeds.
		{
			sb := strings.builder_make(0, 700000, ctx.alloc)
			defer strings.builder_destroy(&sb)
			strings.write_string(&sb, `{"id":3,"op":"query","lang":"jq","filter":".","data":[`)
			for i in 0 ..< 100000 {
				if i > 0 { strings.write_byte(&sb, ',') }
				fmt.sbprintf(&sb, "%d", i)
			}
			strings.write_string(&sb, `]}`)
			resp, ok3 := sock_rpc(fd, &rbuf, strings.to_string(sb), ctx.alloc)
			defer delete(resp, ctx.alloc)
			if !ok3 || !strings.contains(resp, `"ok":true`) || !strings.contains(resp, `99999]`) {
				serve_fail(ctx, fmt.aprintf("large-input echo failed: %.200s", resp, allocator = ctx.alloc)); return
			}
		}

		// 4. Amplification: a 70 MB string generated from `null` input exceeds the
		// default 64 MiB floor and returns only the BUDGET_EXCEEDED envelope.
		r4, ok4 := sock_rpc(fd, &rbuf, `{"id":4,"op":"query","lang":"jq","filter":"\"x\" * 70000000","data":null}`, ctx.alloc)
		defer delete(r4, ctx.alloc)
		if !ok4 || !strings.contains(r4, `"code":"BUDGET_EXCEEDED"`) || !strings.contains(r4, "amplification limit") || strings.contains(r4, `"ok":true`) {
			serve_fail(ctx, fmt.aprintf("amplification case failed: %.200s", r4, allocator = ctx.alloc)); return
		}

		// 5. Streaming + `--max-memory` interaction: per-request max_memory of
		// 4 MiB lowers the floor, cumulative streamed output past 4 MiB stops
		// emission with a BUDGET_EXCEEDED envelope (no success terminator).
		if !sock_send_all(fd, transmute([]u8)string(`{"id":"s5","op":"query","lang":"jq","filter":"range(100000) | \"x\" * 1000","data":null,"stream":true,"budget":{"max_memory":4194304}}` + "\n")) {
			serve_fail(ctx, "send streaming cap failed"); return
		}
		saw_budget := false
		for n := 0; n < 100000; n += 1 {
			line, okl := sock_read_line(fd, &rbuf, 20000, ctx.alloc)
			if !okl {
				break
			}
			is_budget := strings.contains(line, `"code":"BUDGET_EXCEEDED"`) && strings.contains(line, "--max-memory")
			is_done_ok := strings.contains(line, `"done":true`)
			delete(line, ctx.alloc)
			if is_done_ok {
				serve_fail(ctx, "streaming cap unexpectedly succeeded"); return
			}
			if is_budget {
				saw_budget = true
				break
			}
		}
		if !saw_budget {
			serve_fail(ctx, "streaming cap never returned BUDGET_EXCEEDED"); return
		}

		// 6. `"dups": "all"` is rejected on `op: "query"` with `INVALID_REQUEST`.
		r_dups, ok_dups := sock_rpc(fd, &rbuf, `{"id":55,"op":"query","lang":"jq","filter":".","dups":"all","data":{"a":1}}`, ctx.alloc)
		defer delete(r_dups, ctx.alloc)
		if !ok_dups || !strings.contains(r_dups, `"code":"INVALID_REQUEST"`) {
			serve_fail(ctx, fmt.aprintf("dups=all not rejected: %s", r_dups, allocator = ctx.alloc)); return
		}

		// 7. Non-JSON output (`to: "yaml"`) enforces streaming output cap during rendering
		// (both buffered and `stream: true`) via the capped writer.
		r_yaml_cap, ok_yc := sock_rpc(fd, &rbuf, `{"id":56,"op":"query","lang":"jq","filter":"\"x\" * 100000","to":"yaml","data":null,"budget":{"max_memory":32768}}`, ctx.alloc)
		defer delete(r_yaml_cap, ctx.alloc)
		if !ok_yc || !strings.contains(r_yaml_cap, `"code":"BUDGET_EXCEEDED"`) {
			serve_fail(ctx, fmt.aprintf("non-json buffered cap failed: %.200s", r_yaml_cap, allocator = ctx.alloc)); return
		}

		// 8. Connection/server stays healthy afterwards.
		r6, ok6 := sock_rpc(fd, &rbuf, `{"id":6,"op":"query","lang":"jq","filter":".a + 1","data":{"a":41}}`, ctx.alloc)
		defer delete(r6, ctx.alloc)
		if !ok6 || !strings.contains(r6, `"results":[42]`) {
			serve_fail(ctx, fmt.aprintf("post-cap query failed: %s", r6, allocator = ctx.alloc)); return
		}

		cli.serve_request_stop()
	})
	testing.expect_value(t, code, 0)
}
