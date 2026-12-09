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

@(private = "file")
ux_null_writer :: proc() -> io.Writer {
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
ux_sock_connect :: proc(sock_path: string, timeout_ms := i64(3000)) -> posix.FD {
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
		if fd < 0 { return -1 }
		if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK {
			return fd
		}
		posix.close(fd)
		if time.tick_since(deadline) >= limit { return -1 }
		time.sleep(10 * time.Millisecond)
	}
}

@(private = "file")
ux_sock_rpc :: proc(fd: posix.FD, rbuf: ^[dynamic]u8, req_line: string, alloc := context.allocator) -> (resp: string, ok: bool) {
	frame := make([]u8, len(req_line) + 1, alloc)
	defer delete(frame, alloc)
	copy(frame, req_line)
	frame[len(req_line)] = '\n'
	left := frame
	for len(left) > 0 {
		n := posix.send(fd, raw_data(left), c.size_t(len(left)), {})
		if n <= 0 {
			if n < 0 && posix.errno() == .EINTR { continue }
			return "", false
		}
		left = left[int(n):]
	}

	deadline := time.tick_now()
	limit := 4000 * time.Millisecond
	tmp: [2048]u8
	for {
		for i := 0; i < len(rbuf^); i += 1 {
			if rbuf[i] == '\n' {
				out := strings.clone(string(rbuf[:i]), alloc)
				rem := len(rbuf^) - (i + 1)
				if rem > 0 { copy(rbuf[:rem], rbuf[i + 1:]) }
				resize(rbuf, rem)
				return out, true
			}
		}
		if time.tick_since(deadline) >= limit { return "", false }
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
		append(rbuf, ..tmp[:int(n)])
	}
}

// Fix 1: `stury serve` rejects duplicate request fields across envelope, ops, `budget`, `opts`, and `vars`,
// while preserving inline `data` duplicate-key policies.
@(test)
review_ux_serve_rejects_duplicate_request_fields :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	sock_path := join_path(t, dir, "dup.sock")
	owned_tmp := false
	if len(sock_path) > 95 {
		delete(sock_path)
		sock_path = fmt.aprintf("/tmp/stury_dup_%x.sock", rand.uint64())
		owned_tmp = true
	}
	defer {
		if owned_tmp { _ = os.remove(sock_path) }
		delete(sock_path)
	}

	Driver :: struct {
		sock_path: string,
		fail_msg:  string,
		alloc:     runtime.Allocator,
	}
	d := Driver{sock_path = sock_path, alloc = context.allocator}

	client_proc :: proc(raw: rawptr) {
		ctx := (^Driver)(raw)
		defer cli.serve_request_stop()

		fd := ux_sock_connect(ctx.sock_path)
		if fd < 0 {
			ctx.fail_msg = strings.clone("failed to connect to serve socket", ctx.alloc)
			return
		}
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
			resp, ok := ux_sock_rpc(fd, &rbuf, c.req, ctx.alloc)
			defer delete(resp, ctx.alloc)
			if !ok || !strings.contains(resp, `"code":"INVALID_REQUEST"`) || !strings.contains(resp, c.want) {
				ctx.fail_msg = fmt.aprintf("%s: expected INVALID_REQUEST containing %s, got: %s", c.label, c.want, resp, allocator = ctx.alloc)
				return
			}
		}

		// Inline `data` duplicate keys must STILL be preserved so per-request `dups` policy works.
		{
			resp, ok := ux_sock_rpc(fd, &rbuf, `{"id":11,"op":"check","dups":"refuse","data":{"a":1,"a":2}}`, ctx.alloc)
			defer delete(resp, ctx.alloc)
			if !ok || !strings.contains(resp, `"code":"PARSE_ERROR"`) {
				ctx.fail_msg = fmt.aprintf("inline data dups refuse: expected PARSE_ERROR, got: %s", resp, allocator = ctx.alloc)
				return
			}
		}
		{
			resp, ok := ux_sock_rpc(fd, &rbuf, `{"id":12,"op":"query","lang":"jq","filter":".a","dups":"first","data":{"a":1,"a":2}}`, ctx.alloc)
			defer delete(resp, ctx.alloc)
			if !ok || !strings.contains(resp, `"results":[1]`) {
				ctx.fail_msg = fmt.aprintf("inline data dups first: expected results:[1], got: %s", resp, allocator = ctx.alloc)
				return
			}
		}
	}

	sync.mutex_guard(&serve_test_lock)
	cli.serve_reset_stop()
	th := thread.create_and_start_with_data(&d, client_proc)
	code := cli.run_cli({"serve", "--socket", sock_path}, nil, ux_null_writer(), ux_null_writer(), alloc = context.allocator)
	thread.join(th)
	thread.destroy(th)
	cli.serve_reset_stop()

	testing.expect_value(t, code, 0)
	if d.fail_msg != "" {
		testing.expectf(t, false, "serve duplicate field test failed: %s", d.fail_msg)
		delete(d.fail_msg)
	}
}
