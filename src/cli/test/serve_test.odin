#+build darwin, linux, freebsd, openbsd, netbsd
package cli_tests

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "stury:cli"
import "stury:engine"
import "stury:testkit"

@(private = "file")
SERVE_CONNECT_TIMEOUT_MS :: i64(30000) when (ODIN_SANITIZER_FLAGS != {} || ODIN_OPTIMIZATION_MODE == .Minimal || ODIN_OPTIMIZATION_MODE == .None) else i64(4000)

@(private = "file")
SERVE_RPC_TIMEOUT_MS :: i32(30000) when (ODIN_SANITIZER_FLAGS != {} || ODIN_OPTIMIZATION_MODE == .Minimal || ODIN_OPTIMIZATION_MODE == .None) else i32(4000)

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
	rv, seq := unique_tmp_tag()
	p := fmt.aprintf("/tmp/stury_srv_%x_%x.sock", rv, seq, allocator = alloc)
	return p, true
}

@(private = "file")
cleanup_test_sock_path :: proc(sock_path: string, owned_in_tmp: bool, alloc := context.allocator) {
	if owned_in_tmp {
		cstr, _ := strings.clone_to_cstring(sock_path, alloc)
		_ = posix.unlink(cstr)
		delete(cstr, alloc)
	}
	delete(sock_path, alloc)
}

@(private = "file")
unix_connect :: proc(sock_path: string, timeout_ms := SERVE_CONNECT_TIMEOUT_MS) -> posix.FD {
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
			if n < 0 && posix.errno() == .EINTR { continue }
			return false
		}
		left = left[int(n):]
	}
	return true
}

@(private = "file")
sock_read_line :: proc(fd: posix.FD, buf: ^[dynamic]u8, timeout_ms := SERVE_RPC_TIMEOUT_MS, alloc := context.allocator) -> (line: string, ok: bool) {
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
		if time.tick_since(deadline) >= limit {
			return "", false
		}
		pfd := [1]posix.pollfd{{fd = fd, events = {.IN}}}
		pr := posix.poll(raw_data(pfd[:]), 1, 25)
		if pr < 0 {
			if posix.errno() == .EINTR { continue }
			return "", false
		}
		if pr == 0 { continue }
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
	resp, ok = sock_read_line(fd, rbuf, SERVE_RPC_TIMEOUT_MS, alloc)
	if !ok && !sent_ok {
		return "", false
	}
	return resp, ok
}

@(private = "file")
Serve_Driver_Ctx :: struct {
	sock_path:     string,
	dir:           string,
	action:        proc(ctx: ^Serve_Driver_Ctx),
	client_action: proc(sc: ^Serve_Client),
	fail_buf:      [512]u8,
	fail_n:        int,
	alloc:         runtime.Allocator,
}

@(private = "file")
Serve_Client :: struct {
	ctx:  ^Serve_Driver_Ctx,
	fd:   posix.FD,
	rbuf: [dynamic]u8,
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
serve_failf :: proc(ctx: ^Serve_Driver_Ctx, format: string, args: ..any) {
	msg := fmt.aprintf(format, ..args, allocator = ctx.alloc)
	serve_fail(ctx, msg)
	delete(msg, ctx.alloc)
}

@(private = "file")
check_rpc :: proc(sc: ^Serve_Client, req: string, must_contain: []string, must_not_contain: []string = nil) -> bool {
	resp, ok := sock_rpc(sc.fd, &sc.rbuf, req, sc.ctx.alloc)
	defer delete(resp, sc.ctx.alloc)
	if !ok {
		serve_failf(sc.ctx, "rpc failed for %.120s", req)
		return false
	}
	for needle in must_contain {
		if !strings.contains(resp, needle) {
			serve_failf(sc.ctx, "req=%.120s got=%.200s missing=%s", req, resp, needle)
			return false
		}
	}
	for bad in must_not_contain {
		if strings.contains(resp, bad) {
			serve_failf(sc.ctx, "req=%.120s got=%.200s unexpectedly contains=%s", req, resp, bad)
			return false
		}
	}
	return true
}

@(private = "file")
expect_rpc_err :: proc(sc: ^Serve_Client, req, want_code: string, extra_needle := "") -> bool {
	code_tok := fmt.aprintf(`"code":"%s"`, want_code, allocator = sc.ctx.alloc)
	defer delete(code_tok, sc.ctx.alloc)
	if extra_needle != "" {
		return check_rpc(sc, req, {`"ok":false`, code_tok, extra_needle})
	}
	return check_rpc(sc, req, {`"ok":false`, code_tok})
}

@(private = "file")
run_serve_live :: proc(
	t: ^testing.T,
	args: []string,
	sock_path: string,
	dir: string,
	action: proc(ctx: ^Serve_Driver_Ctx),
	client_action: proc(sc: ^Serve_Client) = nil,
	alloc := context.allocator,
) -> int {
	sync.mutex_guard(&stop_signal_test_lock)
	cli.serve_reset_stop()
	defer cli.serve_reset_stop()

	ctx := Serve_Driver_Ctx{
		sock_path     = sock_path,
		dir           = dir,
		action        = action,
		client_action = client_action,
		alloc         = runtime.heap_allocator(),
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

@(private = "file")
with_serve_client :: proc(
	t: ^testing.T,
	dir: string,
	extra_args: []string,
	action: proc(sc: ^Serve_Client),
	client_dir := "",
	loc := #caller_location,
) {
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer cleanup_test_sock_path(sock_path, tmp_owned)

	args := make([dynamic]string, 0, len(extra_args) + 3)
	defer delete(args)
	append(&args, "serve", "--socket", sock_path)
	append(&args, ..extra_args)

	driver_dir := client_dir if client_dir != "" else dir
	code := run_serve_live(t, args[:], sock_path, driver_dir, proc(ctx: ^Serve_Driver_Ctx) {
		defer cli.serve_request_stop()
		fd := unix_connect(ctx.sock_path)
		if fd < 0 { serve_fail(ctx, "connect failed"); return }
		defer posix.close(fd)
		sc := Serve_Client{ctx = ctx, fd = fd, rbuf = make([dynamic]u8, ctx.alloc)}
		defer delete(sc.rbuf)
		ctx.client_action(&sc)
	}, client_action = action)
	testing.expectf(t, code == 0, "serve exited with %d, want 0", code, loc = loc)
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
	expect_cli(t, {"--help"}, stdout_contains = "serve")

	long_path := strings.repeat("a", 120); defer delete(long_path)
	for args in ([?][]string{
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
	}) {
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
	reg_file := write_tmp_str(t, dir, "keep.txt", "important-data")
	reg_in_tmp := false
	if len(reg_file) > 95 {
		delete(reg_file)
		rv, seq := unique_tmp_tag()
		reg_file = fmt.aprintf("/tmp/stury_keep_%x_%x.txt", rv, seq)
		reg_in_tmp = true
		testing.expect(t, os.write_entire_file(reg_file, transmute([]u8)string("important-data")) == nil, "write tmp keep file")
	}
	defer {
		if reg_in_tmp { _ = os.remove(reg_file) }
		delete(reg_file)
	}
	{
		expect_cli(t, {"serve", "--socket", reg_file}, want_code = 2, stderr_contains = "not a socket")
		got, rerr := os.read_entire_file(reg_file, context.allocator)
		testing.expect(t, rerr == nil, "regular file should still exist")
		defer delete(got)
		testing.expect_value(t, string(got), "important-data")
	}

	// 2. Create a stale Unix socket (bind then close without unlink), verify server unlinks and binds with 0600,
	//    rejects a second concurrent server on the same path, and unlinks cleanly on shutdown.
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer cleanup_test_sock_path(sock_path, tmp_owned)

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
		defer cli.serve_request_stop()
		fd := unix_connect(ctx.sock_path)
		if fd < 0 { serve_fail(ctx, "failed to connect to server over stale socket"); return }
		defer posix.close(fd)

		// Verify owner-only 0600 permissions.
		cstr, _ := strings.clone_to_cstring(ctx.sock_path)
		defer delete(cstr)
		st: posix.stat_t
		if posix.lstat(cstr, &st) != .OK {
			serve_fail(ctx, "lstat failed on live socket"); return
		}
		perms := st.st_mode & (posix.S_IRWXU | posix.S_IRWXG | posix.S_IRWXO)
		if perms != {.IRUSR, .IWUSR} {
			serve_fail(ctx, "socket permissions are not 0600"); return
		}

		// Verify a second server refuses to hijack an active socket.
		r2 := cli.run_cli({"serve", "--socket", ctx.sock_path}, nil, Serve_Null_Writer(), Serve_Null_Writer(), false, false, ctx.alloc)
		if r2 != 2 {
			serve_fail(ctx, "second server should exit 2 when socket is already in use"); return
		}

		sc := Serve_Client{ctx = ctx, fd = fd, rbuf = make([dynamic]u8, ctx.alloc)}
		defer delete(sc.rbuf)
		_ = check_rpc(&sc, `{"id":1,"op":"ping"}`, {`"ok":true`})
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

	// Test with --max-cache 2 to exercise hit/miss + LRU eviction across jq, jsonpath, sql, schema.
	with_serve_client(t, dir, {"--max-cache", "2"}, proc(sc: ^Serve_Client) {
		Step :: struct { req: string, want: []string }
		for s in ([?]Step{
			// Ping with string id, int id, omitted id.
			{`{"id":"p1","op":"ping"}`, {`"id":"p1"`, `"ok":true`, `"version":`}},
			{`{"id":42,"op":"ping"}`, {`"id":42`, `"ok":true`}},
			{`{"op":"ping"}`, {`"ok":true`, `"version":`}},
			// Pre-compile jq with vars -> miss, then query -> hit!
			{`{"id":1,"op":"compile","kind":"jq","source":".a + $x","opts":{"vars":["x"]}}`, {`"ok":true`, `"cached":false`, `"key":"`}},
			{`{"id":2,"op":"query","lang":"jq","filter":".a + $x","vars":{"x":5},"data":{"a":10}}`, {`"ok":true`, `"results":[15]`, `"cached":true`}},
			// Pre-compile jsonpath -> miss (cache now full: 2 entries: jq, jsonpath)
			{`{"id":3,"op":"compile","kind":"jsonpath","source":"$.a"}`, {`"ok":true`, `"cached":false`}},
			// Touch jq again so jsonpath becomes LRU!
			{`{"id":4,"op":"query","lang":"jq","filter":".a + $x","vars":{"x":1},"data":{"a":2}}`, {`"results":[3]`, `"cached":true`}},
			// Compile sql -> evicts jsonpath (LRU), keeps jq!
			{`{"id":5,"op":"compile","kind":"sql","source":"SELECT a FROM _"}`, {`"ok":true`, `"cached":false`}},
			// jq should still be cached; jsonpath was evicted so it misses now!
			{`{"id":6,"op":"query","lang":"jq","filter":".a + $x","vars":{"x":2},"data":{"a":3}}`, {`"results":[5]`, `"cached":true`}},
			{`{"id":7,"op":"query","lang":"jsonpath","filter":"$.a","data":{"a":99}}`, {`"results":[99]`, `"cached":false`}},
			// Stats should report entries=2, max=2, evictions=2, active_conns=1.
			{`{"id":8,"op":"stats"}`, {`"entries":2`, `"max":2`, `"evictions":2`, `"active_conns":1`}},
		}) {
			if !check_rpc(sc, s.req, s.want) { return }
		}
	})

	// Verify --max-cache 0 disables caching completely.
	with_serve_client(t, dir, {"--max-cache", "0"}, proc(sc: ^Serve_Client) {
		if !check_rpc(sc, `{"op":"query","lang":"jq","filter":".a","data":{"a":1}}`, {`"cached":false`}) { return }
		if !check_rpc(sc, `{"op":"query","lang":"jq","filter":".a","data":{"a":2}}`, {`"cached":false`}) { return }
		_ = check_rpc(sc, `{"op":"stats"}`, {`"entries":0,"max":0`})
	})
}

@(test)
serve_query_streaming_formats_and_errors :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	with_serve_client(t, dir, nil, proc(sc: ^Serve_Client) {
		// 1. Streaming multi-item framing (`stream: true`)
		if !sock_send_all(sc.fd, transmute([]u8)string(`{"id":"s1","op":"query","lang":"jq","filter":".[]","data":[10,20,30],"stream":true}` + "\n")) {
			serve_fail(sc.ctx, "send stream failed"); return
		}
		for want in ([?]string{
			`{"id":"s1","event":"item","value":10}`,
			`{"id":"s1","event":"item","value":20}`,
			`{"id":"s1","event":"item","value":30}`,
		}) {
			line, okl := sock_read_line(sc.fd, &sc.rbuf, SERVE_RPC_TIMEOUT_MS, sc.ctx.alloc); defer delete(line, sc.ctx.alloc)
			if !okl || line != want {
				serve_failf(sc.ctx, "bad stream frame: %q want %q", line, want); return
			}
		}
		done, okd := sock_read_line(sc.fd, &sc.rbuf, SERVE_RPC_TIMEOUT_MS, sc.ctx.alloc); defer delete(done, sc.ctx.alloc)
		if !okd || !strings.contains(done, `"id":"s1","ok":true,"done":true,"count":3`) {
			serve_failf(sc.ctx, "bad stream done: %q", done); return
		}

		// 2. SQL query over inline JSON array + YAML from/to query
		if !check_rpc(sc, `{"id":2,"op":"query","lang":"sql","filter":"SELECT dept, SUM(n) AS total FROM _ GROUP BY dept ORDER BY dept","data":[{"dept":"a","n":2},{"dept":"b","n":5},{"dept":"a","n":3}]}`, {`"results":[{"dept":"a","total":5},{"dept":"b","total":5}]`}) { return }
		if !check_rpc(sc, `{"id":3,"op":"query","lang":"jq","filter":"{x: .a}","from":"yaml","to":"yaml","data":"a: 42\n"}`, {`"ok":true,"output":"x: 42\n"`}) { return }

		// 3. Error recovery on the SAME persistent connection
		Err_Case :: struct { req, want_code: string }
		for ec in ([?]Err_Case{
			{`{bad json`, "INVALID_JSON"},
			{`{"id":10,"op":"nope"}`, "UNKNOWN_OP"},
			{`{"id":11,"op":"ping","bogus":1}`, "INVALID_REQUEST"},
			{`{"id":12,"op":"query","lang":"jq","filter":". [","data":1}`, "COMPILE_ERROR"},
			{`{"id":13,"op":"query","lang":"jq","filter":"error(\"boom\")","data":1}`, "RUNTIME_ERROR"},
			{`{"id":14,"op":"query","lang":"jq","filter":".","from":"notafmt","data":"x"}`, "UNSUPPORTED_FORMAT"},
		}) {
			if !expect_rpc_err(sc, ec.req, ec.want_code) { return }
		}

		// Connection is still alive and healthy after all errors!
		_ = check_rpc(sc, `{"id":"alive","op":"ping"}`, {`"id":"alive","ok":true`})
	})
}

@(test)
serve_check_and_convert_fmt :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	with_serve_client(t, dir, nil, proc(sc: ^Serve_Client) {
		Step :: struct { req: string, want: []string }
		for s in ([?]Step{
			// 1. JSON Schema valid (miss) -> invalid (hit)
			{`{"id":1,"op":"check","schema":{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}},"data":{"id":7}}`, {`"valid":true`, `"cached":false`}},
			{`{"id":2,"op":"check","schema":{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}},"data":{"id":"nope"}}`, {`"valid":false`, `"cached":true`, `"/id"`}},
			// 2. SQL DDL schema check
			{`{"id":3,"op":"check","schema_format":"ddl","schema":"CREATE TABLE users (id INT NOT NULL, name TEXT NOT NULL);","data":{"id":1,"name":"ada"}}`, {`"valid":true`}},
			{`{"id":4,"op":"check","schema_format":"ddl","schema":"CREATE TABLE users (id INT NOT NULL, name TEXT NOT NULL);","data":{"id":"bad"}}`, {`"valid":false`, `"cached":true`}},
			// 3. XSD & DTD schema checks over XML
			{`{"id":5,"op":"check","schema_format":"xsd","schema":"<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"><xs:element name=\"item\" type=\"xs:integer\"/></xs:schema>","from":"xml","data":"<item>42</item>"}`, {`"valid":true`}},
			{`{"id":6,"op":"check","schema_format":"xsd","schema":"<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\"><xs:element name=\"item\" type=\"xs:integer\"/></xs:schema>","from":"xml","data":"<item>abc</item>"}`, {`"valid":false`}},
			{`{"id":61,"op":"check","schema_format":"dtd","schema":"<!ELEMENT root (item+)><!ELEMENT item (#PCDATA)>","from":"xml","data":"<root><item>a</item></root>"}`, {`"valid":true`}},
			{`{"id":62,"op":"check","schema_format":"dtd","schema":"<!ELEMENT root (item+)><!ELEMENT item (#PCDATA)>","from":"xml","data":"<root/>"}`, {`"valid":false`}},
			// 4. Duplicate key refusal (`dups: "refuse"`)
			{`{"id":7,"op":"check","from":"json","dups":"refuse","data":"{\"a\":1,\"a\":2}"}`, {`"ok":false`, `"code":"PARSE_ERROR"`}},
			// 5. `convert` and `fmt`
			{`{"id":8,"op":"fmt","from":"yaml","to":"json","data":"b: 1\na: 2\n","compact":true,"sort_keys":true}`, {`"output":"{\"a\":2,\"b\":1}"`}},
			{`{"id":9,"op":"fmt","data":"{\"b\":1,\"a\":2}","indent":2,"sort_keys":true}`, {`"ok":true,"output":"{\n  \"a\": 2,\n  \"b\": 1\n}"`}},
		}) {
			if !check_rpc(sc, s.req, s.want) { return }
		}
	})
}

@(test)
serve_budgets_request_cap_and_allow_files :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	outer_dir := make_tmp_dir(t); defer drop_tmp_dir(outer_dir)

	// Prepare files inside `dir` (allowed when `--allow-files`) and `outer_dir` (must always be denied).
	p_data := write_tmp_str(t, dir, "data.json", `{"v":123}`); defer delete(p_data)
	p_sub := write_tmp_str(t, dir, "sub.json", `{"type":"integer"}`); defer delete(p_sub)
	p_mod := write_tmp_str(t, dir, "mod.jq", `def inc: . + 1;`); defer delete(p_mod)
	p_out := write_tmp_str(t, outer_dir, "secret.json", `{"secret":1}`); defer delete(p_out)

	// 1. Default strict mode (no --allow-files) + tight budgets + max-request-bytes cap.
	with_serve_client(t, dir, {"--max-steps", "40", "--max-nodes", "20", "--max-request-bytes", "200"}, proc(sc: ^Serve_Client) {
		Err_Case :: struct { req, code: string }
		for ec in ([?]Err_Case{
			// Client tries to override max_steps higher than server cap (40) -> clamped -> BUDGET_EXCEEDED!
			{`{"id":1,"op":"query","lang":"jq","filter":"[range(1000)]","data":null,"budget":{"max_steps":999999}}`, "BUDGET_EXCEEDED"},
			// Exceeding max_nodes cap
			{`{"id":2,"op":"query","lang":"jq","filter":".","data":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22]}`, "BUDGET_EXCEEDED"},
			// Tighter per-request max_memory budget triggers BUDGET_EXCEEDED
			{`{"id":21,"op":"query","lang":"jq","filter":"\"abcdef\" * 2000","data":null,"budget":{"max_memory":2048}}`, "BUDGET_EXCEEDED"},
			// Default --allow-files=false denies: file path, jq import, external $ref, SQL file URI.
			{`{"id":3,"op":"query","lang":"jq","filter":".","file":"data.json"}`, "FORBIDDEN_IO"},
			{`{"id":4,"op":"query","lang":"jq","filter":"import \"mod\" as m; m::inc","data":1}`, "FORBIDDEN_IO"},
			{`{"id":5,"op":"check","schema":{"$ref":"sub.json"},"data":1}`, "FORBIDDEN_IO"},
			{`{"id":6,"op":"query","lang":"sql","filter":"SELECT * FROM 'data.json'","data":[]}`, "FORBIDDEN_IO"},
		}) {
			if !expect_rpc_err(sc, ec.req, ec.code) { return }
		}

		// Oversized request (> 200 bytes) returns REQUEST_TOO_LARGE
		big := strings.repeat("a", 240, sc.ctx.alloc); defer delete(big, sc.ctx.alloc)
		big_req := fmt.aprintf(`{{"op":"ping","x":"%s"}}`, big, allocator = sc.ctx.alloc); defer delete(big_req, sc.ctx.alloc)
		_ = expect_rpc_err(sc, big_req, "REQUEST_TOO_LARGE")
	})

	// 2. Opt-in `--allow-files --schema-ref <dir> -L <dir>` allows contained access and still blocks escapes!
	with_serve_client(t, dir, {"--allow-files", "--schema-ref", dir, "-L", dir}, proc(sc: ^Serve_Client) {
		if !check_rpc(sc, `{"id":1,"op":"query","lang":"jq","filter":".v","file":"data.json"}`, {`"results":[123]`}) { return }
		esc_req := fmt.aprintf(`{{"id":2,"op":"query","lang":"jq","filter":".","file":"%s/secret.json"}}`, sc.ctx.dir, allocator = sc.ctx.alloc)
		defer delete(esc_req, sc.ctx.alloc)
		if !expect_rpc_err(sc, esc_req, "FORBIDDEN_IO") { return }
		if !check_rpc(sc, `{"id":3,"op":"query","lang":"jq","filter":"import \"mod\" as m; m::inc","data":41}`, {`"results":[42]`}) { return }
		_ = check_rpc(sc, `{"id":4,"op":"check","schema":{"$ref":"sub.json"},"data":7}`, {`"valid":true`})
	}, client_dir = outer_dir)
}

@(test)
serve_concurrent_clients_and_idle_timeout :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer cleanup_test_sock_path(sock_path, tmp_owned)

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
				if fd < 0 { sync.atomic_store(&a.err, 1); return }
				defer posix.close(fd)
				rbuf := make([dynamic]u8, alloc)
				defer delete(rbuf)

				rpc_has :: proc(fd: posix.FD, rbuf: ^[dynamic]u8, req, want: string, alloc: runtime.Allocator) -> bool {
					resp, ok := sock_rpc(fd, rbuf, req, alloc); defer delete(resp, alloc)
					return ok && strings.contains(resp, want)
				}
				for iter in 0 ..< 8 {
					// Mix jq, jsonpath, sql, fmt, and edit across different keys to trigger evictions.
					tbuf: [256]u8
					if !rpc_has(fd, &rbuf, fmt.bprintf(tbuf[:], `{{"id":1,"op":"query","lang":"jq","filter":".a + %d","data":{{"a":%d}}}}`, iter % 4, a.id), fmt.aprintf(`"results":[%d]`, a.id + (iter % 4), allocator = context.temp_allocator), alloc) { sync.atomic_store(&a.err, 2); return }
					if !rpc_has(fd, &rbuf, `{"id":2,"op":"check","schema":{"type":"string","pattern":"^[a-z]+[0-9]+$"},"data":"abc123"}`, `"valid":true`, alloc) { sync.atomic_store(&a.err, 3); return }
					if !rpc_has(fd, &rbuf, `{"id":3,"op":"query","lang":"sql","filter":"SELECT x FROM _ WHERE x > 1","data":[{"x":1},{"x":5}]}`, `"results":[{"x":5}]`, alloc) { sync.atomic_store(&a.err, 4); return }
					if !rpc_has(fd, &rbuf, fmt.bprintf(tbuf[:], `{{"id":4,"op":"fmt","data":{{"k":%d}},"compact":true}}`, iter % 5), fmt.aprintf(`"output":"{{\"k\":%d}}"`, iter % 5, allocator = context.temp_allocator), alloc) { sync.atomic_store(&a.err, 5); return }
					if !rpc_has(fd, &rbuf, fmt.bprintf(tbuf[:], `{{"id":5,"op":"edit","filter":".k = .k + 1","data":"{{\"k\":%d}}"}}`, a.id), fmt.aprintf(`{{\"k\":%d}}`, a.id + 1, allocator = context.temp_allocator), alloc) { sync.atomic_store(&a.err, 6); return }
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
				serve_failf(ctx, "concurrent client %d failed with code %d", i, args[i].err)
				return
			}
		}
		cli.serve_request_stop()
	})
	testing.expect_value(t, code, 0)

	// 2. `--idle-timeout` shuts server down automatically with exit 0 and unlinks socket.
	{
		sync.mutex_guard(&stop_signal_test_lock)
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

	p_mod := write_tmp_str(t, dir, "foo.jq", "module {\"name\":\"foo\"};\ndef inc: . + 1;\n"); defer delete(p_mod)

	// 1. Without `--allow-files`: `modulemeta` on a cached jq program must never UAR stack memory,
	//    and tight `budget.max_memory: 64` on `.[] | .a` must cleanly return `BUDGET_EXCEEDED` (no SIGSEGV).
	with_serve_client(t, dir, nil, proc(sc: ^Serve_Client) {
		for _ in 0 ..< 2 {
			if !expect_rpc_err(sc, `{"id":1,"op":"query","lang":"jq","filter":"modulemeta","data":"foo"}`, "RUNTIME_ERROR") { return }
		}
		if !expect_rpc_err(sc, `{"id":2,"op":"query","lang":"jq","filter":".[] | .a","data":[{"a":1}],"budget":{"max_memory":64}}`, "BUDGET_EXCEEDED") { return }
		_ = expect_rpc_err(sc, `{"id":3,"op":"query","lang":"jq","filter":".[] | .a","data":[{"a":1}],"stream":true,"budget":{"max_memory":64}}`, "BUDGET_EXCEEDED")
	})

	// 2. With `--allow-files`: concurrent `modulemeta` across multiple workers hitting the SAME cached `jq.Program`
	//    must succeed with zero UAR and zero TSan data races.
	sock_path, tmp_owned := make_test_sock_path(t, dir)
	defer cleanup_test_sock_path(sock_path, tmp_owned)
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
				serve_failf(ctx, "concurrent modulemeta client %d failed (%d)", i, args[i].err)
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

	// Create a named FIFO (must fail immediately with FORBIDDEN_IO without blocking!)
	fifo_path := join_path(t, dir, "pipe.fifo"); defer delete(fifo_path)
	cfifo, _ := strings.clone_to_cstring(fifo_path); defer delete(cfifo)
	testing.expect(t, posix.mkfifo(cfifo, {.IRUSR, .IWUSR}) == .OK, "mkfifo failed")

	// Create a regular file larger than per-request `max_memory: 256`
	z1024 := strings.repeat("z", 1024); defer delete(z1024)
	big_json_body := strings.concatenate({`{"x":"`, z1024, `"}`}); defer delete(big_json_body)
	p_big := write_tmp_str(t, dir, "big.json", big_json_body); defer delete(p_big)
	p_small := write_tmp_str(t, dir, "small.json", `{"a":1}`); defer delete(p_small)
	p_cfg := write_tmp_str(t, dir, "stury.toml", "version = 1\n[check]\nformat_assert = true\n"); defer delete(p_cfg)

	with_serve_client(t, dir, {"--allow-files", "--schema-ref", dir, "--config", p_cfg}, proc(sc: ^Serve_Client) {
		Err_Case :: struct { req, code: string }
		for ec in ([?]Err_Case{
			{`{"id":1,"op":"query","lang":"jq","filter":".","file":"pipe.fifo"}`, "FORBIDDEN_IO"},
			{`{"id":2,"op":"query","lang":"jq","filter":".","file":"big.json","budget":{"max_memory":256}}`, "BUDGET_EXCEEDED"},
			{`{"id":3,"op":"query","lang":"sql","filter":"SELECT * FROM 'small.json'","data":[]}`, "FORBIDDEN_IO"},
			{`{"id":4,"op":"query","lang":"jq","filter":".","to":"toml","stream":true,"data":1}`, "RUNTIME_ERROR"},
			{`{"id":5,"op":"check","from":"ndjson","data":"{\"a\":1}\n"}`, "UNSUPPORTED_FORMAT"},
			{`{"id":6,"op":"fmt","from":"ndjson","to":"json","data":"{\"a\":1}\n"}`, "UNSUPPORTED_FORMAT"},
		}) {
			if !expect_rpc_err(sc, ec.req, ec.code) { return }
		}
		// `[check] format_assert = true` from `stury.toml` applied to `serve`
		_ = check_rpc(sc, `{"id":7,"op":"check","schema":{"type":"string","format":"email"},"data":"not-an-email"}`, {`"valid":false`})
	})
}

@(test)
serve_xlsx_ods_convert_and_check :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	src_json := write_tmp_str(t, dir, "rows.json", `[{"id":1,"city":"Prague"}]`); defer delete(src_json)
	for fmt_name in ([?]string{"xlsx", "ods"}) {
		r := invoke({"fmt", "--to", fmt_name, src_json}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "fmt %s: %s", fmt_name, r.stderr)
		fname := strings.concatenate({"rows.", fmt_name}); defer delete(fname)
		p := write_tmp_file(t, dir, fname, transmute([]u8)r.stdout); defer delete(p)
	}

	with_serve_client(t, dir, {"--allow-files", "--schema-ref", dir}, proc(sc: ^Serve_Client) {
		Step :: struct { req: string, want: []string }
		for s in ([?]Step{
			{`{"id":1,"op":"fmt","from":"xlsx","to":"json","compact":true,"file":"rows.xlsx"}`, {`"ok":true`, `\"city\":\"Prague\"`}},
			{`{"id":2,"op":"fmt","from":"ods","to":"json","compact":true,"file":"rows.ods"}`, {`"ok":true`, `\"city\":\"Prague\"`}},
			{`{"id":3,"op":"check","from":"xlsx","file":"rows.xlsx"}`, {`"valid":true`}},
			{`{"id":4,"op":"check","from":"ods","file":"rows.ods"}`, {`"valid":true`}},
		}) {
			if !check_rpc(sc, s.req, s.want) { return }
		}
		_ = expect_rpc_err(sc, `{"id":5,"op":"fmt","from":"xlsx","file":"rows.xlsx"}`, "UNSUPPORTED_FORMAT")
	})
}

@(test)
serve_stream_ndjson_mode_and_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	with_serve_client(t, dir, nil, proc(sc: ^Serve_Client) {
		// 1. Socket file permissions must be strictly 0600 (no group/other bits).
		cpath, cerr := strings.clone_to_cstring(sc.ctx.sock_path, sc.ctx.alloc)
		if cerr == nil {
			defer delete(cpath, sc.ctx.alloc)
			st: posix.stat_t
			if posix.stat(cpath, &st) == .OK {
				bad_bits := st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH}
				if bad_bits != {} {
					serve_failf(sc.ctx, "socket permissions too open: %v", st.st_mode)
					return
				}
			}
		}

		// 2. Streaming query with `to: "ndjson"` must emit compact single-line NDJSON (indent=0), not pretty indent=2.
		if !sock_send_all(sc.fd, transmute([]u8)string(`{"id":1,"op":"query","lang":"jq","filter":".","data":{"a":1,"b":2},"to":"ndjson","stream":true}` + "\n")) {
			serve_fail(sc.ctx, "send stream ndjson failed"); return
		}
		ev1, ok1 := sock_read_line(sc.fd, &sc.rbuf, alloc = sc.ctx.alloc); defer delete(ev1, sc.ctx.alloc)
		ev2, ok2 := sock_read_line(sc.fd, &sc.rbuf, alloc = sc.ctx.alloc); defer delete(ev2, sc.ctx.alloc)
		if !ok1 || !ok2 || !strings.contains(ev1, `"event":"item"`) || strings.contains(ev1, `\n  `) || !strings.contains(ev1, `\"a\":1`) {
			serve_failf(sc.ctx, "stream ndjson should be compact, got: %s | %s", ev1, ev2); return
		}

		// 3. `convert` with compact output under tight `budget.max_memory` should not pre-allocate `len(raw_data)` and falsely fail.
		sb := strings.builder_make(0, 102000, sc.ctx.alloc); defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"id":2,"op":"fmt","from":"json","to":"json","compact":true,"budget":{"max_memory":350000},"data":"{`)
		for _ in 0 ..< 100000 { strings.write_byte(&sb, ' ') }
		strings.write_string(&sb, `\"k\":1}"}`)
		_ = check_rpc(sc, strings.to_string(sb), {`"ok":true`, `\"k\":1`})
	})
}

@(test)
serve_option_validation_and_ddl_xsd_wiring :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	with_serve_client(t, dir, nil, proc(sc: ^Serve_Client) {
		// 1-2. Syntax-only `check`, DDL/XSD/DTD option validation, empty jsonpath vars, and layout conflicts.
		for req in ([?]string{
			`{"id":1,"op":"check","data":{},"draft":"7"}`,
			`{"id":2,"op":"check","data":{},"format_assert":true}`,
			`{"id":3,"op":"check","data":{},"max_errors":5}`,
			`{"id":4,"op":"compile","kind":"schema","source":"CREATE TABLE t (id INT);","opts":{"schema_format":"ddl","draft":"7"}}`,
			`{"id":5,"op":"compile","kind":"schema","source":"CREATE TABLE t (id INT);","opts":{"schema_format":"ddl","dups":"refuse"}}`,
			`{"id":6,"op":"compile","kind":"schema","source":"<!ELEMENT r EMPTY>","opts":{"schema_format":"dtd","format_assert":true}}`,
			`{"id":7,"op":"check","schema":"CREATE TABLE t (id INT);","schema_format":"ddl","draft":"7","data":{"id":1}}`,
			`{"id":8,"op":"check","schema":"<!ELEMENT r EMPTY>","schema_format":"dtd","format_assert":true,"from":"xml","data":"<r/>"}`,
			`{"id":11,"op":"query","lang":"jsonpath","filter":"$","data":1,"vars":{}}`,
			`{"id":14,"op":"fmt","from":"json","to":"json","indent":-1,"tab":false,"data":{"a":1}}`,
			`{"id":15,"op":"fmt","from":"json","to":"json","indent":2,"tab":true,"data":{"a":1}}`,
			`{"id":16,"op":"fmt","from":"json","to":"json","compact":true,"indent":2,"data":{"a":1}}`,
			`{"id":17,"op":"fmt","from":"json","to":"csv","indent":2,"data":[{"a":1}]}`,
			`{"id":18,"op":"fmt","from":"json","to":"ndjson","indent":2,"data":{"a":1}}`,
			`{"id":19,"op":"fmt","from":"json","to":"table","indent":2,"data":[{"a":1}]}`,
		}) {
			if !expect_rpc_err(sc, req, "INVALID_REQUEST") { return }
		}

		// 3. DDL `format_assert` is wired and cache-keyed distinctly (`false` vs `true`).
		if !check_rpc(sc, `{"id":9,"op":"check","schema":"CREATE TABLE t (id UUID NOT NULL);","schema_format":"ddl","format_assert":false,"data":{"id":"not-a-uuid"}}`, {`"valid":true`}) { return }
		if !check_rpc(sc, `{"id":10,"op":"check","schema":"CREATE TABLE t (id UUID NOT NULL);","schema_format":"ddl","format_assert":true,"data":{"id":"not-a-uuid"}}`, {`"valid":false`}) { return }

		// 4. SQL vars accepted.
		if !check_rpc(sc, `{"id":12,"op":"query","lang":"sql","filter":"SELECT $x AS v","data":[{"a":1}],"vars":{"x":42}}`, {`"ok":true`, `"v":42`}) { return }

		// 5. Key-order-independent `tab:true` + `indent:-1` succeeds with tab indent.
		_ = check_rpc(sc, `{"id":13,"op":"fmt","from":"json","to":"json","tab":true,"indent":-1,"data":{"a":1}}`, {`"ok":true`, `\t\"a\": 1`})
	})
}

@(test)
serve_request_timeout_cancels_and_recovers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	req_timeout := "250" when (ODIN_SANITIZER_FLAGS != {} || ODIN_OPTIMIZATION_MODE == .Minimal || ODIN_OPTIMIZATION_MODE == .None) else "100"
	with_serve_client(t, dir, {"--request-timeout", req_timeout, "--max-steps", "10000000000"}, proc(sc: ^Serve_Client) {
		if !expect_rpc_err(sc, `{"id":1,"op":"query","lang":"jq","filter":"until(. < 0; . + 1)","data":0}`, "TIMEOUT") { return }
		_ = check_rpc(sc, `{"id":2,"op":"query","lang":"jq","filter":". + 1","data":41}`, {`"ok":true`, `42`})
	})
}

@(test)
serve_rejects_duplicate_request_fields :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	with_serve_client(t, dir, nil, proc(sc: ^Serve_Client) {
		Case :: struct { req, want: string }
		for c in ([?]Case{
			{`{"id":1,"id":2,"op":"ping"}`, `"duplicate field \"id\""`},
			{`{"id":2,"op":"ping","op":"stats"}`, `"duplicate field \"op\""`},
			{`{"id":3,"op":"query","lang":"jq","filter":".a","filter":".b","data":{"a":1,"b":2}}`, `"duplicate field \"filter\""`},
			{`{"id":4,"op":"check","data":{},"data":{"a":1}}`, `"duplicate field \"data\""`},
			{`{"id":5,"op":"fmt","to":"yaml","to":"toml","data":{"a":1}}`, `"duplicate field \"to\""`},
			{`{"id":6,"op":"compile","kind":"jq","source":".a","source":".b"}`, `"duplicate field \"source\""`},
			{`{"id":7,"op":"query","lang":"jq","filter":".","data":{},"budget":{"max_steps":10,"max_steps":20}}`, `"duplicate budget field \"max_steps\""`},
			{`{"id":8,"op":"compile","kind":"jq","source":"$x","opts":{"vars":["x"],"vars":["y"]}}`, `"duplicate option \"vars\""`},
			{`{"id":9,"op":"compile","kind":"schema","source":{},"opts":{"draft":"7","draft":"2020-12"}}`, `"duplicate compile option \"draft\""`},
			{`{"id":10,"op":"query","lang":"jq","filter":"$x","data":{},"vars":{"x":1,"x":2}}`, `"duplicate variable name in \"vars\""`},
		}) {
			if !expect_rpc_err(sc, c.req, "INVALID_REQUEST", c.want) { return }
		}

		// Inline `data` duplicate keys must still be preserved so per-request `dups` policy works.
		if !expect_rpc_err(sc, `{"id":11,"op":"check","dups":"refuse","data":{"a":1,"a":2}}`, "PARSE_ERROR") { return }
		_ = check_rpc(sc, `{"id":12,"op":"query","lang":"jq","filter":".a","dups":"first","data":{"a":1,"a":2}}`, {`"results":[1]`})
	})
}

@(test)
serve_default_safety_ceilings :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Disable wall-clock request timeout so ASan/TSan instrumentation cannot hit TIMEOUT before the default 10M step budget fires.
	with_serve_client(t, dir, {"--request-timeout", "0"}, proc(sc: ^Serve_Client) {
		if !expect_rpc_err(sc, `{"id":1,"op":"query","lang":"jq","filter":"until(. > 20000000; . + 1)","data":0}`, "BUDGET_EXCEEDED") { return }
		if !expect_rpc_err(sc, `{"id":2,"op":"query","lang":"jq","filter":"\"a\" * 400000000","data":null}`, "BUDGET_EXCEEDED") { return }

		// Default safety ceilings reject low-cardinality SQL join bomb with BUDGET_EXCEEDED.
		sb := strings.builder_make(0, 8192, sc.ctx.alloc); defer strings.builder_destroy(&sb)
		strings.write_string(&sb, `{"id":3,"op":"query","lang":"sql","filter":"SELECT a.k FROM _ a JOIN _ b ON a.k = b.k JOIN _ c ON a.k = c.k","data":[`)
		for i in 0 ..< 400 {
			if i > 0 { strings.write_byte(&sb, ',') }
			strings.write_string(&sb, `{"k":1}`)
		}
		strings.write_string(&sb, `]}`)
		if !expect_rpc_err(sc, strings.to_string(sb), "BUDGET_EXCEEDED") { return }

		// Server stays healthy after rejecting bombs.
		_ = check_rpc(sc, `{"id":4,"op":"query","lang":"jq","filter":".a + 1","data":{"a":41}}`, {`"results":[42]`})
	})
}

@(test)
serve_query_output_amplification_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	with_serve_client(t, dir, nil, proc(sc: ^Serve_Client) {
		// 1-2. Normal output & moderate streaming (items + done terminator).
		if !check_rpc(sc, `{"id":1,"op":"query","lang":"jq","filter":".a","data":{"a":1}}`, {`"ok":true`, `"results":[1]`}) { return }
		if !sock_send_all(sc.fd, transmute([]u8)string(`{"id":"s1","op":"query","lang":"jq","filter":".[]","data":[10,20,30],"stream":true}` + "\n")) { serve_fail(sc.ctx, "send stream failed"); return }
		for want in ([?]string{`{"id":"s1","event":"item","value":10}`, `{"id":"s1","event":"item","value":20}`, `{"id":"s1","event":"item","value":30}`, `"ok":true,"done":true,"count":3`}) {
			line, okl := sock_read_line(sc.fd, &sc.rbuf, SERVE_RPC_TIMEOUT_MS, sc.ctx.alloc); defer delete(line, sc.ctx.alloc)
			if !okl || (line != want && !strings.contains(line, want)) { serve_failf(sc.ctx, "bad stream line: %q want %q", line, want); return }
		}

		// 3. Legitimate large output from a large input scales with input bytes (100x), so echoing a ~600 KiB array succeeds.
		{
			sb := strings.builder_make(0, 700000, sc.ctx.alloc); defer strings.builder_destroy(&sb)
			strings.write_string(&sb, `{"id":3,"op":"query","lang":"jq","filter":".","data":[`)
			for i in 0 ..< 100000 {
				if i > 0 { strings.write_byte(&sb, ',') }
				fmt.sbprintf(&sb, "%d", i)
			}
			strings.write_string(&sb, `]}`)
			if !check_rpc(sc, strings.to_string(sb), {`"ok":true`, `99999]`}) { return }
		}

		// 4. Amplification: a 70 MB string from `null` input exceeds the 64 MiB floor -> BUDGET_EXCEEDED only.
		if !check_rpc(sc, `{"id":4,"op":"query","lang":"jq","filter":"\"x\" * 70000000","data":null}`, {`"code":"BUDGET_EXCEEDED"`, "amplification limit"}, {`"ok":true`}) { return }

		// 5. Streaming + `--max-memory` interaction: per-request max_memory of 4 MiB lowers the floor.
		if !sock_send_all(sc.fd, transmute([]u8)string(`{"id":"s5","op":"query","lang":"jq","filter":"range(100000) | \"x\" * 1000","data":null,"stream":true,"budget":{"max_memory":4194304}}` + "\n")) {
			serve_fail(sc.ctx, "send streaming cap failed"); return
		}
		saw_budget := false
		for n := 0; n < 100000; n += 1 {
			line, okl := sock_read_line(sc.fd, &sc.rbuf, SERVE_RPC_TIMEOUT_MS, sc.ctx.alloc)
			if !okl { break }
			is_budget := strings.contains(line, `"code":"BUDGET_EXCEEDED"`) && strings.contains(line, "--max-memory")
			is_done_ok := strings.contains(line, `"done":true`)
			delete(line, sc.ctx.alloc)
			if is_done_ok { serve_fail(sc.ctx, "streaming cap unexpectedly succeeded"); return }
			if is_budget { saw_budget = true; break }
		}
		if !saw_budget { serve_fail(sc.ctx, "streaming cap never returned BUDGET_EXCEEDED"); return }

		// 6-8. `"dups": "all"` rejected, non-JSON output cap enforced, connection stays healthy afterwards.
		if !expect_rpc_err(sc, `{"id":55,"op":"query","lang":"jq","filter":".","dups":"all","data":{"a":1}}`, "INVALID_REQUEST") { return }
		if !expect_rpc_err(sc, `{"id":56,"op":"query","lang":"jq","filter":"\"x\" * 100000","to":"yaml","data":null,"budget":{"max_memory":32768}}`, "BUDGET_EXCEEDED") { return }
		_ = check_rpc(sc, `{"id":6,"op":"query","lang":"jq","filter":".a + 1","data":{"a":41}}`, {`"results":[42]`})
	})
}

@(private = "file")
extract_u64_field :: proc(json_str, prefix: string) -> (val: u64, ok: bool) {
	idx := strings.index(json_str, prefix)
	if idx < 0 { return 0, false }
	rest := json_str[idx + len(prefix):]
	end := 0
	for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' {
		end += 1
	}
	if end == 0 { return 0, false }
	return strconv.parse_u64_of_base(rest[:end], 10)
}

@(test)
serve_s3fifo_scan_resistance_promotion_and_ghost :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. O(1) lookup correctness by filter source and 16-hex compiled key across 64 programs.
	with_serve_client(t, dir, {"--max-cache", "64"}, proc(sc: ^Serve_Client) {
		N :: 64
		keys := make([]string, N, sc.ctx.alloc)
		defer {
			for k in keys { delete(k, sc.ctx.alloc) }
			delete(keys, sc.ctx.alloc)
		}
		for i in 0 ..< N {
			req := fmt.aprintf(`{{"id":%d,"op":"compile","kind":"jq","source":". + %d"}}`, i + 1, i, allocator = sc.ctx.alloc)
			resp, ok := sock_rpc(sc.fd, &sc.rbuf, req, sc.ctx.alloc)
			delete(req, sc.ctx.alloc)
			if !ok || !strings.contains(resp, `"cached":false`) {
				delete(resp, sc.ctx.alloc)
				serve_failf(sc.ctx, "compile %d failed", i); return
			}
			k := extract_json_key_str(resp, alloc = sc.ctx.alloc)
			delete(resp, sc.ctx.alloc)
			if len(k) != 16 {
				delete(k, sc.ctx.alloc)
				serve_failf(sc.ctx, "compile %d bad key len", i); return
			}
			keys[i] = k
		}
		for i in 0 ..< N {
			req := fmt.aprintf(`{{"id":%d,"op":"query","key":"%s","data":10}}`, 100 + i, keys[i], allocator = sc.ctx.alloc)
			want := fmt.aprintf(`"results":[%d]`, 10 + i, allocator = sc.ctx.alloc)
			ok := check_rpc(sc, req, {`"ok":true`, `"cached":true`, want})
			delete(req, sc.ctx.alloc)
			delete(want, sc.ctx.alloc)
			if !ok { return }
		}
		if !expect_rpc_err(sc, `{"id":900,"op":"query","key":"deadbeefdeadbeef","data":1}`, "CACHE_MISS") { return }
		if !expect_rpc_err(sc, `{"id":901,"op":"query","key":"not-valid-hex-!!","data":1}`, "CACHE_MISS") { return }
		_ = check_rpc(sc, `{"id":902,"op":"stats"}`, {`"entries":64`, `"max":64`, `"evictions":0`})
	})

	// 2. Small -> Main promotion and scan resistance (`max_cache=10` -> Small ~1, Main ~9).
	with_serve_client(t, dir, {"--max-cache", "10"}, proc(sc: ^Serve_Client) {
		// Insert hot filter and touch it once so it promotes from Small -> Main on scan eviction.
		if !check_rpc(sc, `{"id":1,"op":"query","lang":"jq","filter":". + 7","data":1}`, {`"results":[8]`, `"cached":false`}) { return }
		if !check_rpc(sc, `{"id":2,"op":"query","lang":"jq","filter":". + 7","data":2}`, {`"results":[9]`, `"cached":true`}) { return }

		// Run a 30-item one-shot scan (3x cache capacity) — LRU/FIFO would evict `. + 7`, S3-FIFO keeps it in Main.
		for i in 0 ..< 30 {
			req := fmt.aprintf(`{{"id":%d,"op":"query","lang":"jq","filter":". + %d","data":1}}`, 100 + i, 100 + i, allocator = sc.ctx.alloc)
			ok := check_rpc(sc, req, {`"cached":false`})
			delete(req, sc.ctx.alloc)
			if !ok { return }
		}
		if !check_rpc(sc, `{"id":3,"op":"query","lang":"jq","filter":". + 7","data":3}`, {`"results":[10]`, `"cached":true`}) { return }

		// Run a second 20-item one-shot scan; `. + 7` still stays cached in Main.
		for i in 0 ..< 20 {
			req := fmt.aprintf(`{{"id":%d,"op":"query","lang":"jq","filter":". + %d","data":1}}`, 200 + i, 200 + i, allocator = sc.ctx.alloc)
			ok := check_rpc(sc, req, {`"cached":false`})
			delete(req, sc.ctx.alloc)
			if !ok { return }
		}
		_ = check_rpc(sc, `{"id":4,"op":"query","lang":"jq","filter":". + 7","data":4}`, {`"results":[11]`, `"cached":true`})
	})

	// 3. Ghost re-admission (`max_cache=4` -> Small=1, Main=3, Ghost=3):
	//    evict cold `. + 1` from Small into Ghost, re-insert on miss -> admitted directly to Main,
	//    then verify it survives a subsequent one-shot scan that evicts from Small.
	with_serve_client(t, dir, {"--max-cache", "4"}, proc(sc: ^Serve_Client) {
		for f in ([?]int{1, 2, 3, 4, 5}) {
			req := fmt.aprintf(`{{"id":%d,"op":"query","lang":"jq","filter":". + %d","data":0}}`, f, f, allocator = sc.ctx.alloc)
			ok := check_rpc(sc, req, {`"cached":false`})
			delete(req, sc.ctx.alloc)
			if !ok { return }
		}
		// `. + 1` was evicted from Small into Ghost; this miss re-admits `. + 1` directly into Main!
		if !check_rpc(sc, `{"id":10,"op":"query","lang":"jq","filter":". + 1","data":0}`, {`"results":[1]`, `"cached":false`}) { return }

		// Subsequent 6-item cold scan churns Small without evicting `. + 1` from Main.
		for s in 0 ..< 6 {
			req := fmt.aprintf(`{{"id":%d,"op":"query","lang":"jq","filter":". + %d","data":0}}`, 50 + s, 50 + s, allocator = sc.ctx.alloc)
			ok := check_rpc(sc, req, {`"cached":false`})
			delete(req, sc.ctx.alloc)
			if !ok { return }
		}
		_ = check_rpc(sc, `{"id":99,"op":"query","lang":"jq","filter":". + 1","data":5}`, {`"results":[6]`, `"cached":true`})
	})
}

@(test)
serve_doc_cache_bounds_and_eviction :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 1. Entry count bound (`--max-cache 3`).
	with_serve_client(t, dir, {"--max-cache", "3"}, proc(sc: ^Serve_Client) {
		for i in 0 ..< 5 {
			req := fmt.aprintf(`{{"id":%d,"op":"fmt","data":{{"k":%d}},"compact":true}}`, i + 1, i, allocator = sc.ctx.alloc)
			ok := check_rpc(sc, req, {`"ok":true`})
			delete(req, sc.ctx.alloc)
			if !ok { return }
		}
		_ = check_rpc(sc, `{"id":10,"op":"stats"}`, {`"doc_cache":{"entries":3,"max":3`, `"evictions":2`})
	})

	// 2. `--max-cache 0` disables doc_cache completely.
	with_serve_client(t, dir, {"--max-cache", "0"}, proc(sc: ^Serve_Client) {
		for i in 0 ..< 2 {
			req := fmt.aprintf(`{{"id":%d,"op":"fmt","data":{{"k":1}},"compact":true}}`, i + 1, allocator = sc.ctx.alloc)
			ok := check_rpc(sc, req, {`"ok":true`})
			delete(req, sc.ctx.alloc)
			if !ok { return }
		}
		_ = check_rpc(sc, `{"id":3,"op":"stats"}`, {`"doc_cache":{"entries":0,"max":0,"bytes":0`})
	})

	// 3. Memory byte bound (`--max-memory 262144` caps `doc_cache.max_bytes = 262144` and evicts before `max_entries=16`).
	with_serve_client(t, dir, {"--max-cache", "16", "--max-memory", "262144"}, proc(sc: ^Serve_Client) {
		for i in 0 ..< 4 {
			pad := strings.repeat("a", 80000, sc.ctx.alloc)
			req := fmt.aprintf(`{{"id":%d,"op":"fmt","data":"{{\"i\":%d,\"s\":\"%s\"}}","compact":true}}`, i + 1, i, pad, allocator = sc.ctx.alloc)
			delete(pad, sc.ctx.alloc)
			ok := check_rpc(sc, req, {`"ok":true`})
			delete(req, sc.ctx.alloc)
			if !ok { return }
		}
		resp, ok := sock_rpc(sc.fd, &sc.rbuf, `{"id":10,"op":"stats"}`, sc.ctx.alloc)
		defer delete(resp, sc.ctx.alloc)
		if !ok { serve_fail(sc.ctx, "stats rpc failed"); return }
		dc_idx := strings.index(resp, `"doc_cache":{`)
		if dc_idx < 0 { serve_failf(sc.ctx, "missing doc_cache in %s", resp); return }
		dc_sub := resp[dc_idx:]
		entries, ok_e := extract_u64_field(dc_sub, `"entries":`)
		cur_b, ok_b := extract_u64_field(dc_sub, `"bytes":`)
		max_b, ok_mb := extract_u64_field(dc_sub, `"max_bytes":`)
		evict, ok_ev := extract_u64_field(dc_sub, `"evictions":`)
		if !ok_e || !ok_b || !ok_mb || !ok_ev || max_b != 262144 || cur_b > max_b || entries >= 4 || evict == 0 {
			serve_failf(sc.ctx, "unexpected byte-bounded doc_cache stats: %s", resp)
		}
	})
}

@(test)
serve_doc_cache_rpc_file_mtime_size_inode_and_content :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	p_cfg := write_tmp_str(t, dir, "cfg.json", `{"v":1}`); defer delete(p_cfg)
	p_dup := write_tmp_str(t, dir, "dup.json", `{"a":1,"a":2}`); defer delete(p_dup)
	p_arr := write_tmp_str(t, dir, "arr.json", `[1,2,3,4,5,6]`); defer delete(p_arr)
	p_csv := write_tmp_str(t, dir, "rows.csv", "a,b\n1,2\n"); defer delete(p_csv)

	t0 := time.Time{_nsec = 1_700_000_000_000_000_000}
	testing.expect(t, os.chtimes(p_cfg, t0, t0) == nil, "chtimes t0")

	with_serve_client(t, dir, {"--allow-files", "--schema-ref", dir}, proc(sc: ^Serve_Client) {
		// 1. Initial miss on `fmt`, then hits on `fmt`, `edit`, syntax `check`, and `diff`.
		if !check_rpc(sc, `{"id":1,"op":"fmt","file":"cfg.json","compact":true}`, {`"output":"{\"v\":1}"`}) { return }
		if !check_rpc(sc, `{"id":2,"op":"fmt","file":"cfg.json","compact":true}`, {`"output":"{\"v\":1}"`}) { return }
		if !check_rpc(sc, `{"id":3,"op":"edit","file":"cfg.json","filter":".v = 9"}`, {`"ok":true`, `\"v\":9`}) { return }
		if !check_rpc(sc, `{"id":4,"op":"check","file":"cfg.json"}`, {`"valid":true`}) { return }
		if !check_rpc(sc, `{"id":5,"op":"diff","old_file":"cfg.json","new_file":"cfg.json"}`, {`"equal":true`}) { return }
		if !check_rpc(sc, `{"id":6,"op":"stats"}`, {`"doc_cache":{"entries":1`, `"hits":5`}) { return }

		cfg_p := fmt.aprintf("%s/cfg.json", sc.ctx.dir, allocator = sc.ctx.alloc); defer delete(cfg_p, sc.ctx.alloc)
		tmp_p := fmt.aprintf("%s/tmp.json", sc.ctx.dir, allocator = sc.ctx.alloc); defer delete(tmp_p, sc.ctx.alloc)
		t1 := time.Time{_nsec = 1_700_000_005_000_000_000}

		// 2. Same size + same inode + changed mtime -> cache invalidates!
		if os.write_entire_file(cfg_p, transmute([]u8)string(`{"v":2}`)) != nil { serve_fail(sc.ctx, "overwrite cfg.json"); return }
		_ = os.chtimes(cfg_p, t1, t1)
		if !check_rpc(sc, `{"id":7,"op":"fmt","file":"cfg.json","compact":true}`, {`"output":"{\"v\":2}"`}) { return }
		// 3. Same size + same mtime + new inode (atomic rename) -> cache invalidates!
		if os.write_entire_file(tmp_p, transmute([]u8)string(`{"v":3}`)) != nil { serve_fail(sc.ctx, "write tmp.json"); return }
		_ = os.chtimes(tmp_p, t1, t1)
		if os.rename(tmp_p, cfg_p) != nil { serve_fail(sc.ctx, "rename tmp.json"); return }
		if !check_rpc(sc, `{"id":8,"op":"fmt","file":"cfg.json","compact":true}`, {`"output":"{\"v\":3}"`}) { return }
		// 4. Same mtime + size change -> cache invalidates!
		if os.write_entire_file(cfg_p, transmute([]u8)string(`{"v":100}`)) != nil { serve_fail(sc.ctx, "resize cfg.json"); return }
		_ = os.chtimes(cfg_p, t1, t1)
		if !check_rpc(sc, `{"id":9,"op":"fmt","file":"cfg.json","compact":true}`, {`"output":"{\"v\":100}"`}) { return }

		// 5. `dups` policy isolation on the same file.
		if !check_rpc(sc, `{"id":10,"op":"fmt","file":"dup.json","dups":"first","compact":true}`, {`"output":"{\"a\":1}"`}) { return }
		if !check_rpc(sc, `{"id":11,"op":"fmt","file":"dup.json","dups":"last","compact":true}`, {`"output":"{\"a\":2}"`}) { return }

		// 6. Tighter per-request budget still enforces `BUDGET_EXCEEDED` even after default-budget cache population.
		if !check_rpc(sc, `{"id":12,"op":"check","file":"arr.json"}`, {`"valid":true`}) { return }
		if !expect_rpc_err(sc, `{"id":13,"op":"check","file":"arr.json","budget":{"max_nodes":2}}`, "BUDGET_EXCEEDED") { return }

		// 7. Inline content cache hit and invalidation on content change.
		if !check_rpc(sc, `{"id":14,"op":"fmt","data":"{\"x\":1}","compact":true}`, {`"output":"{\"x\":1}"`}) { return }
		if !check_rpc(sc, `{"id":15,"op":"fmt","data":"{\"x\":1}","compact":true}`, {`"output":"{\"x\":1}"`}) { return }
		if !check_rpc(sc, `{"id":16,"op":"fmt","data":"{\"x\":2}","compact":true}`, {`"output":"{\"x\":2}"`}) { return }

		// 8. Format option isolation (`no_header` false vs true on the same CSV file).
		if !check_rpc(sc, `{"id":17,"op":"fmt","from":"csv","to":"json","file":"rows.csv","compact":true}`, {`"output":"[{\"a\":\"1\",\"b\":\"2\"}]"`}) { return }
		if !check_rpc(sc, `{"id":18,"op":"fmt","from":"csv","to":"json","file":"rows.csv","no_header":true,"compact":true}`, {`"output":"[[\"a\",\"b\"],[\"1\",\"2\"]]"`}) { return }

		// 9. `json:jcs` in `convert` and `query` (single output canonicalizes; >1 outputs refused instead of wrapping in `[...]`).
		if !check_rpc(sc, `{"id":19,"op":"fmt","from":"json","to":"json:jcs","data":"{\"b\":1.0,\"a\":-0}"}`, {`"output":"{\"a\":0,\"b\":1}"`}) { return }
		if !check_rpc(sc, `{"id":20,"op":"query","lang":"jq","filter":"{b:1.0,a:-0}","to":"json:jcs","data":"null"}`, {`"output":"{\"a\":0,\"b\":1}"`}) { return }
		_ = expect_rpc_err(sc, `{"id":21,"op":"query","lang":"jq","filter":".[]","to":"json:jcs","data":"[1,2]"}`, "RUNTIME_ERROR")
		// Regressions: G218-F03 (cached vars UAF), G243-F01/F02, G218-F01, G240-F02/F03.
		for rep in 0 ..< 3 {
			if !check_rpc(sc, `{"id":30,"op":"query","lang":"jq","filter":"[$p,$q]","vars":{"p":1,"q":2},"data":null}`, {`"results":[[1,2]]`}) { _ = rep; return }
		}
		if !check_rpc(sc, `{"id":31,"op":"query","lang":"jq","filter":"empty","to":"yaml","data":null}`, {`"output":""`}) { return }
		if !check_rpc(sc, `{"id":32,"op":"query","lang":"jq","filter":"empty","to":"toml","data":null}`, {`"output":""`}) { return }
		if !check_rpc(sc, `{"id":33,"op":"query","lang":"jq","filter":".[]","to":"ndjson","data":[{"a":1},{"a":2}]}`, {`"output":"{\"a\":1}\n{\"a\":2}\n"`}) { return }
		if !check_rpc(sc, `{"id":34,"op":"fmt","from":"csv","to":"ndjson","data":"a,b\n1,2\n3,4\n"}`, {`"output":"{\"a\":\"1\",\"b\":\"2\"}\n{\"a\":\"3\",\"b\":\"4\"}\n"`}) { return }
		if !expect_rpc_err(sc, `{"id":35,"op":"fmt","from":"yaml","to":"yaml","data":"&k a: 1\n"}`, "RUNTIME_ERROR") { return }
		if !expect_rpc_err(sc, `{"id":36,"op":"query","lang":"jq","filter":"import \"nope_missing\" as n; .","data":null}`, "COMPILE_ERROR") { return }
		if !check_rpc(sc, `{"id":37,"op":"fmt","from":"csv","to":"json","file":"rows.csv","all_sheets":false,"no_header":true,"compact":true}`, {`"output":"[[\"a\",\"b\"],[\"1\",\"2\"]]"`}) { return }
	})
}

@(test)
serve_csv_tsv_output_and_ratio_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// 256 KiB of spaces compressed as gzip (>100x ratio above 64 KiB floor).
	spaces := make([]u8, 256 * 1024); defer delete(spaces)
	for i in 0 ..< len(spaces) { spaces[i] = ' ' }
	gz, cerr := engine.compress_bytes(.Gzip, spaces)
	testing.expect_value(t, cerr, engine.Compress_Error.None)
	defer delete(gz)
	p_bomb := write_tmp_file(t, dir, "bomb.json.gz", gz); defer delete(p_bomb)

	with_serve_client(t, dir, {"--allow-files", "--schema-ref", dir}, proc(sc: ^Serve_Client) {
		if !check_rpc(sc, `{"id":1,"op":"fmt","from":"json","to":"csv","data":"[{\"a\":1,\"b\":\"x\"},{\"a\":2,\"b\":\"y\"}]"}`, {`"ok":true`, `"output":"a,b\n1,x\n2,y\n"`}) { return }
		if !check_rpc(sc, `{"id":2,"op":"fmt","from":"json","to":"tsv","data":"[{\"a\":1,\"b\":\"x\"},{\"a\":2,\"b\":\"y\"}]"}`, {`"ok":true`, `"output":"a\tb\n1\tx\n2\ty\n"`}) { return }
		if !check_rpc(sc, `{"id":3,"op":"query","lang":"jq","filter":".[]","from":"json","to":"csv","data":"[{\"a\":1,\"b\":\"x\"},{\"a\":2,\"b\":\"y\"}]"}`, {`"ok":true`, `"output":"a,b\n1,x\n2,y\n"`}) { return }
		if !check_rpc(sc, `{"id":4,"op":"query","lang":"jq","filter":".[]","from":"json","to":"tsv","data":"[{\"a\":1,\"b\":\"x\"},{\"a\":2,\"b\":\"y\"}]"}`, {`"ok":true`, `"output":"a\tb\n1\tx\n2\ty\n"`}) { return }
		_ = expect_rpc_err(sc, `{"id":5,"op":"fmt","from":"json","file":"bomb.json.gz"}`, "BUDGET_EXCEEDED")
	})
}

@(test)
serve_sq_compile_and_query :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)
	p_helper := write_tmp_str(t, dir, "helper.sq", "def scale(x) = x * 2\n"); defer delete(p_helper)

	with_serve_client(t, dir, {"--allow-files", "-L", dir}, proc(sc: ^Serve_Client) {
		if !check_rpc(sc, `{"id":1,"op":"query","lang":"sq","filter":"input.a + 1","data":{"a":41}}`, {`"ok":true`, `"results":[42]`}) { return }
		resp, rok := sock_rpc(sc.fd, &sc.rbuf, `{"id":2,"op":"compile","kind":"sq","source":"input.name"}`, sc.ctx.alloc)
		if !rok { serve_fail(sc.ctx, "compile sq rpc failed"); return }
		prefix := `"key":"`
		idx := strings.index(resp, prefix)
		if idx < 0 { serve_failf(sc.ctx, "compile sq missing key: %s", resp); return }
		rest := resp[idx + len(prefix):]
		end := strings.index_byte(rest, '"')
		if end < 0 { serve_failf(sc.ctx, "compile sq bad key: %s", resp); return }
		key := rest[:end]
		req := fmt.aprintf(`{{"id":3,"op":"query","lang":"sq","key":"%s","data":{{"name":"ada"}}}}`, key, allocator = sc.ctx.alloc)
		defer delete(req, sc.ctx.alloc)
		if !check_rpc(sc, req, {`"ok":true`, `"results":["ada"]`}) { return }

		// Compile errors for sq report real line and column.
		bad_resp, brok := sock_rpc(sc.fd, &sc.rbuf, `{"id":4,"op":"compile","kind":"sq","source":"let x = 1;\nunknown_fn(x)"}`, sc.ctx.alloc)
		if !brok { serve_fail(sc.ctx, "compile bad sq rpc failed"); return }
		if !strings.contains(bad_resp, `"code":"COMPILE_ERROR"`) || !strings.contains(bad_resp, `"line":2`) || !strings.contains(bad_resp, `"col":1`) {
			serve_failf(sc.ctx, "expected COMPILE_ERROR at 2:1, got: %s", bad_resp)
		}

		// `include` works with `--allow-files`, auto-appends `.sq`, and invalidates cache on edit.
		lib_path, _ := filepath.join({sc.ctx.dir, "helper.sq"}, sc.ctx.alloc)
		defer delete(lib_path, sc.ctx.alloc)
		if !check_rpc(sc, `{"id":5,"op":"query","lang":"sq","filter":"include \"helper\"\nscale(input.v)","data":{"v":5}}`, {`"ok":true`, `"results":[10]`}) { return }
		// Modify helper.sq (advance size so mtime+size definitely differ even on coarse filesystems).
		_ = os.write_entire_file(lib_path, transmute([]u8)string("def scale(x) = x * 10   \n"))
		if !check_rpc(sc, `{"id":6,"op":"query","lang":"sq","filter":"include \"helper\"\nscale(input.v)","data":{"v":5}}`, {`"ok":true`, `"results":[50]`}) { return }
	})

	// Without `--allow-files`, `include` is refused with FORBIDDEN_IO.
	with_serve_client(t, dir, {}, proc(sc: ^Serve_Client) {
		_ = expect_rpc_err(sc, `{"id":1,"op":"query","lang":"sq","filter":"include \"helper\"\nscale(input.v)","data":{"v":5}}`, "FORBIDDEN_IO")
	})
}

