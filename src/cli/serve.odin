package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

// Persistent NDJSON protocol helpers, stop hooks, and request dispatcher for `stury serve`.

@(private)
SERVE_PLATFORM_SUPPORTED :: ODIN_OS == .Darwin || ODIN_OS == .Linux || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD || ODIN_OS == .Windows

when !SERVE_PLATFORM_SUPPORTED {
	@(private)
	serve_max_socket_path_len :: proc "contextless" () -> int {
		return 103
	}

	@(private)
	run_serve :: proc(_: ^Options, _: io.Writer, stderr_w: io.Writer, _: runtime.Allocator) -> int {
		fmt.wprintln(stderr_w, "stury: error: serve is only supported on Unix (domain sockets) and Windows (named pipes)")
		return EXIT_USAGE
	}
}

// Process-wide atomic stop flag set by OS signal handlers (or tests via `serve_request_stop`).
@(private)
serve_stop_flag: i32

// Signals an active `stury serve` loop to stop (primarily for tests).
@(optimization_mode = "favor_size")
serve_request_stop :: proc() {
	sync.atomic_store(&serve_stop_flag, 1)
}

// Clears the `stury serve` stop flag.
@(optimization_mode = "favor_size")
serve_reset_stop :: proc() {
	sync.atomic_store(&serve_stop_flag, 0)
}

@(private)
serve_is_stopped :: #force_inline proc() -> bool {
	return sync.atomic_load(&serve_stop_flag) != 0
}

// Maximum length of a Windows named pipe path (`\\.\pipe\<name>`).
SERVE_WINDOWS_MAX_PIPE_NAME :: 256

@(private = "file")
SERVE_WINDOWS_PIPE_PREFIX :: `\\.\pipe\`

@(private = "file", optimization_mode = "favor_size")
is_valid_pipe_suffix_char :: proc "contextless" (b: u8) -> bool {
	if b < 0x20 || b == 0x7f {
		return false
	}
	switch b {
	case '\\', '/', ':', '*', '?', '"', '<', '>', '|':
		return false
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
is_valid_pipe_suffix :: proc "contextless" (suffix: string) -> bool {
	if len(suffix) == 0 || suffix == "." || suffix == ".." || len(SERVE_WINDOWS_PIPE_PREFIX) + len(suffix) > SERVE_WINDOWS_MAX_PIPE_NAME {
		return false
	}
	for b in transmute([]u8)suffix {
		if !is_valid_pipe_suffix_char(b) { return false }
	}
	return true
}

// Hermetic in-memory `stury serve --stdio` runner with bounded defaults and `serve_allow_files = false`.
@(optimization_mode = "favor_size")
serve_stdio_bytes :: proc(
	src: []u8,
	stdout_w, stderr_w: io.Writer,
	alloc := context.allocator,
) -> int {
	_ = stderr_w
	o := Options{
		command                 = .Serve,
		serve_stdio             = true,
		serve_allow_files       = false,
		serve_max_cache         = 16,
		serve_max_request_bytes = 32768,
		schema_ref              = "/fuzz",
		no_config               = true,
		budget                  = {depth = 64, memory = 4 * 1024 * 1024, steps = 25000},
		allocator               = alloc,
	}
	return run_serve_stdio(&o, src, stdout_w, alloc)
}

// Persistent NDJSON server over stdin/stdout (`stury serve --stdio`).
// Works on all platforms (Unix, Windows, WASI) and supports `stdin_override` for direct unit testing.
@(private, optimization_mode = "favor_size")
run_serve_stdio :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	stdout_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	_, has_override := stdin_override.?
	if !has_override {
		serve_reset_stop()
	}

	srv: Serve_State
	serve_state_init(&srv, o, alloc)
	srv.ignore_global_stop = has_override
	defer serve_state_destroy(&srv)

	Stdio_Ctx :: struct {
		w: io.Writer,
	}
	stdio_write_fn :: proc(ctx: rawptr, data: []u8) -> bool {
		c := (^Stdio_Ctx)(ctx)
		if c == nil || c.w.procedure == nil { return false }
		if !write_all_to(c.w, data) { return false }
		if c.w.data != rawptr(os.stdout) && c.w.data != rawptr(os.stderr) {
			if f, has_f := io.to_flusher(c.w); has_f {
				if io.flush(f) != .None { return false }
			}
		}
		return true
	}

	sctx := Stdio_Ctx{w = stdout_w}
	sw := Serve_Writer{fn = stdio_write_fn, ctx = &sctx}
	slots := [1]Serve_Conn_Slot{{srv = &srv, in_use = true}}
	slot := &slots[0]
	sync.atomic_add(&srv.active_conns, 1)
	defer sync.atomic_sub(&srv.active_conns, 1)

	when ODIN_OS != .WASI {
		Watchdog_State :: struct {
			srv:         ^Serve_State,
			slots:       []Serve_Conn_Slot,
			mu:          sync.Mutex,
			cv:          sync.Cond,
			stop:        bool,
			interval_ms: u64,
		}
		wd: Watchdog_State
		wd_th: ^thread.Thread
		if srv.request_timeout_ms > 0 {
			wd = Watchdog_State{
				srv         = &srv,
				slots       = slots[:],
				interval_ms = min(max(srv.request_timeout_ms / 2, u64(1)), u64(25)),
			}
			wd_proc :: proc(t: ^thread.Thread) {
				st := (^Watchdog_State)(t.data)
				sync.mutex_lock(&st.mu)
				defer sync.mutex_unlock(&st.mu)
				for !st.stop {
					sync.cond_wait_with_timeout(&st.cv, &st.mu, time.Duration(st.interval_ms) * time.Millisecond)
					if st.stop { break }
					serve_check_slot_deadlines(st.srv, st.slots)
				}
			}
			old_alloc := context.allocator
			context.allocator = srv.lalloc
			wd_th = thread.create(wd_proc)
			context.allocator = old_alloc
			if wd_th != nil {
				wd_th.data = &wd
				thread.start(wd_th)
			}
		}
		defer if wd_th != nil {
			sync.mutex_lock(&wd.mu)
			wd.stop = true
			sync.cond_signal(&wd.cv)
			sync.mutex_unlock(&wd.mu)
			old_alloc := context.allocator
			context.allocator = srv.lalloc
			thread.join(wd_th)
			thread.destroy(wd_th)
			context.allocator = old_alloc
		}
	}

	buf := make([dynamic]u8, 0, 4096, srv.lalloc)
	defer delete(buf)

	if ov, has_ov := stdin_override.?; has_ov {
		if len(ov) > 0 && serve_conn_feed_chunk(slot, &buf, ov, &sw) {
			serve_conn_flush_eof(slot, buf[:], &sw)
		}
		return EXIT_OK
	}

	tmp: [4096]u8
	feed_ok := true
	for !serve_is_stopped() && !sw.failed {
		n, rerr := os.read(os.stdin, tmp[:])
		if n > 0 {
			if !serve_conn_feed_chunk(slot, &buf, tmp[:n], &sw) {
				feed_ok = false
				break
			}
			continue
		}
		if rerr != nil {
			if os_is_eintr(rerr) { continue }
			break
		}
		break
	}
	if feed_ok && !sw.failed && !serve_is_stopped() {
		serve_conn_flush_eof(slot, buf[:], &sw)
	}
	return EXIT_OK
}

// Normalizes a `--socket` value into a local Windows named pipe path (`\\.\pipe\<name>`).
// Accepts explicit `\\.\pipe\<name>` (or `//./pipe/<name>`) directly; rejects remote UNC pipes
// (`\\host\pipe\...`) and invalid names; sanitizes plain names or local paths (e.g. `stury.sock`
// or `/tmp/stury.sock`) into `\\.\pipe\<sanitized-name>`.
@(optimization_mode = "favor_size")
serve_normalize_pipe_name :: proc(raw: string, alloc := context.allocator) -> (pipe_name: string, ok: bool) {
	if len(raw) == 0 {
		return "", false
	}
	for b in transmute([]u8)raw {
		if b == 0 {
			return "", false
		}
	}

	// Explicit local pipe prefix (`\\.\pipe\` or `//./pipe/`, case-insensitive on `pipe`).
	if len(raw) >= len(SERVE_WINDOWS_PIPE_PREFIX) &&
	   (strings.equal_fold(raw[:len(SERVE_WINDOWS_PIPE_PREFIX)], SERVE_WINDOWS_PIPE_PREFIX) ||
	    strings.equal_fold(raw[:len(SERVE_WINDOWS_PIPE_PREFIX)], "//./pipe/")) {
		suffix := raw[len(SERVE_WINDOWS_PIPE_PREFIX):]
		if !is_valid_pipe_suffix(suffix) {
			return "", false
		}
		return strings.concatenate({SERVE_WINDOWS_PIPE_PREFIX, suffix}, alloc), true
	}

	// Reject remote UNC paths (`\\server\...` or `//server/...`) to enforce local-only security.
	if strings.has_prefix(raw, `\\`) || strings.has_prefix(raw, "//") {
		return "", false
	}

	// Sanitize a plain name or file path (e.g. `stury.sock`, `/tmp/stury.sock`, `C:\Temp\stury.sock`).
	s := raw
	for strings.has_prefix(s, "./") || strings.has_prefix(s, `.\`) {
		s = s[2:]
	}
	sb := strings.builder_make(0, len(SERVE_WINDOWS_PIPE_PREFIX) + len(s), alloc)
	strings.write_string(&sb, SERVE_WINDOWS_PIPE_PREFIX)
	last_sep := true // trim leading underscores produced from leading `/` or `\`
	wrote_non_sep := false
	for b in transmute([]u8)s {
		if is_valid_pipe_suffix_char(b) {
			strings.write_byte(&sb, b)
			last_sep = false
			wrote_non_sep = true
		} else if !last_sep {
			strings.write_byte(&sb, '_')
			last_sep = true
		}
	}
	res := strings.to_string(sb)
	for len(res) > len(SERVE_WINDOWS_PIPE_PREFIX) && res[len(res) - 1] == '_' {
		pop(&sb.buf)
		res = strings.to_string(sb)
	}
	if !wrote_non_sep || !is_valid_pipe_suffix(res[len(SERVE_WINDOWS_PIPE_PREFIX):]) {
		strings.builder_destroy(&sb)
		return "", false
	}
	return res, true
}

// ---- NDJSON response writer

@(private)
Serve_Write_Fn :: #type proc(ctx: rawptr, data: []u8) -> bool

@(private)
Serve_Writer :: struct {
	fn:     Serve_Write_Fn,
	ctx:    rawptr,
	failed: bool,
}

@(private, optimization_mode = "favor_size")
serve_writer_send :: proc(w: ^Serve_Writer, data: []u8) -> bool {
	if w == nil || w.failed {
		return false
	}
	if len(data) == 0 {
		return true
	}
	if w.fn == nil || !w.fn(w.ctx, data) {
		w.failed = true
		return false
	}
	return true
}

@(private, optimization_mode = "favor_size")
serve_write_id_prefix :: proc(sb: ^strings.Builder, id_raw: string) {
	if len(id_raw) > 0 {
		strings.write_string(sb, `"id":`)
		strings.write_string(sb, id_raw)
		strings.write_byte(sb, ',')
	}
}

@(private, optimization_mode = "favor_size")
serve_write_error :: proc(w: ^Serve_Writer, id_raw, code, msg: string, line := u64(0), col := u64(0), alloc := context.allocator) {
	sb := strings.builder_make(0, 128 + len(msg), alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	strings.write_string(&sb, `"ok":false,"error":{"code":`)
	write_json_escaped_string(&sb, code)
	strings.write_string(&sb, `,"message":`)
	write_json_escaped_string(&sb, msg)
	if line > 0 {
		fmt.sbprintf(&sb, `,"line":%d,"col":%d`, line, col)
	}
	strings.write_string(&sb, "}}\n")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}

@(private, optimization_mode = "favor_size")
serve_write_errorf :: proc(w: ^Serve_Writer, id_raw, code: string, alloc: runtime.Allocator, format: string, args: ..any) {
	msg := fmt.aprintf(format, ..args, allocator = alloc)
	defer delete(msg, alloc)
	serve_write_error(w, id_raw, code, msg, alloc = alloc)
}

@(private, optimization_mode = "favor_size")
serve_ok_begin :: proc(id_raw: string, cap_hint: int, alloc: runtime.Allocator) -> strings.Builder {
	sb := strings.builder_make(0, cap_hint + len(id_raw) + 32, alloc)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	strings.write_string(&sb, `"ok":true,`)
	return sb
}

@(private, optimization_mode = "favor_size")
serve_ok_finish :: proc(w: ^Serve_Writer, sb: ^strings.Builder) {
	strings.write_string(sb, "}\n")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb^))
	strings.builder_destroy(sb)
}

@(private, optimization_mode = "favor_size")
serve_ok_finish_cached :: proc(w: ^Serve_Writer, sb: ^strings.Builder, cached: bool) {
	strings.write_string(sb, `,"cached":true` if cached else `,"cached":false`)
	serve_ok_finish(w, sb)
}

@(private, optimization_mode = "favor_size")
serve_check_cancel_timeout :: proc(w: ^Serve_Writer, id_raw, op_name: string, alloc: runtime.Allocator, req_cancel, req_timed_out: ^u32) -> bool {
	if req_timed_out != nil && sync.atomic_load(req_timed_out) != 0 {
		serve_write_errorf(w, id_raw, "TIMEOUT", alloc, "%s execution deadline exceeded", op_name)
		return false
	}
	if req_cancel != nil && sync.atomic_load(req_cancel) != 0 {
		serve_write_error(w, id_raw, "RUNTIME_ERROR", "request cancelled", alloc = alloc)
		return false
	}
	return true
}

@(private)
Serve_Field_Bit :: struct {
	name: string,
	bit:  u32,
}

@(private, optimization_mode = "favor_size")
serve_match_field_bit :: proc(table: []Serve_Field_Bit, seen: ^u32, k: string) -> (bit: u32, matched: bool, dup: bool) {
	for e in table {
		if e.name == k {
			if (seen^ & e.bit) != 0 {
				return e.bit, true, true
			}
			seen^ |= e.bit
			return e.bit, true, false
		}
	}
	return 0, false, false
}

@(private, optimization_mode = "favor_size")
serve_claim_field :: proc(
	table: []Serve_Field_Bit,
	seen: ^u32,
	k: string,
	w: ^Serve_Writer,
	id_raw: string,
	alloc: runtime.Allocator,
	unknown_fmt := "unknown field %q",
	dup_fmt := "duplicate field %q",
) -> (bit: u32, ok: bool) {
	b, matched, dup := serve_match_field_bit(table, seen, k)
	if !matched {
		serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, unknown_fmt, k)
		return 0, false
	}
	if dup {
		serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, dup_fmt, k)
		return 0, false
	}
	return b, true
}

@(private)
Serve_Obj_Iter :: struct {
	r:     tape.Reader,
	ch:    tape.Children,
	key:   string,
	alloc: runtime.Allocator,
}

@(private, optimization_mode = "favor_size")
serve_obj_open :: proc(doc: ^tape.Document, node: tape.Node_Index, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator, open_err := "failed to inspect request") -> (it: Serve_Obj_Iter, ok: bool) {
	it = {r = {doc = doc}, alloc = alloc}
	cerr: runtime.Allocator_Error
	it.ch, _, cerr = tape.children(it.r, node, alloc, .Group)
	if cerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", open_err, alloc = alloc)
		return {}, false
	}
	return it, true
}

@(private, optimization_mode = "favor_size")
serve_obj_close :: proc(it: ^Serve_Obj_Iter) {
	delete(it.key, it.alloc)
	it.key = ""
	tape.destroy_children(&it.ch)
}

@(private, optimization_mode = "favor_size")
serve_obj_next :: proc(it: ^Serve_Obj_Iter, w: ^Serve_Writer, id_raw: string, key_err := "invalid request key") -> (k: string, cv: tape.Node_Index, more: bool, ok: bool) {
	delete(it.key, it.alloc)
	it.key = ""
	ck, val, p := tape.next_child(it.r, &it.ch, .Group)
	if p != .Found { return "", tape.NO_NODE, false, true }
	ks, kok := decode_node_str(it.r.doc, ck, it.alloc)
	if !kok {
		serve_write_error(w, id_raw, "INVALID_REQUEST", key_err, alloc = it.alloc)
		return "", tape.NO_NODE, false, false
	}
	it.key = ks
	return ks, val, true, true
}

@(private, optimization_mode = "favor_size")
serve_req_next_field :: proc(
	it: ^Serve_Obj_Iter,
	inp: ^Serve_Input_Fields,
	fields: []Serve_Field_Bit,
	seen: ^u32,
	w: ^Serve_Writer,
	id_raw: string,
	allow_sheet := false,
	allow_data_file := true,
	forbid_dups_all := false,
	key_err := "invalid request key",
	unknown_fmt := "unknown field %q",
	dup_fmt := "duplicate field %q",
) -> (k: string, cv: tape.Node_Index, more: bool, ok: bool) {
	for {
		fk, fv, fmore, fok := serve_obj_next(it, w, id_raw, key_err)
		if !fok || !fmore { return "", tape.NO_NODE, false, fok }
		if inp != nil {
			if cm, cok := serve_try_parse_common_field(inp, it.r.doc, fk, fv, w, id_raw, it.alloc, allow_sheet, allow_data_file, forbid_dups_all); cm {
				if !cok { return "", tape.NO_NODE, false, false }
				continue
			}
		}
		if _, cok := serve_claim_field(fields, seen, fk, w, id_raw, it.alloc, unknown_fmt, dup_fmt); !cok {
			return "", tape.NO_NODE, false, false
		}
		return fk, fv, true, true
	}
}

// ---- Request decode and validation

@(private, optimization_mode = "favor_size")
is_tape_exceeded :: proc "contextless" (err: tape.Error) -> bool {
	if err == nil { return false }
	_, is_ex := err.(tape.Exceeded)
	return is_ex
}

@(private, optimization_mode = "favor_size")
decode_node_str :: proc(doc: ^tape.Document, node: tape.Node_Index, alloc: runtime.Allocator) -> (s: string, ok: bool) {
	if int(node) < 0 || int(node) >= len(doc.nodes) || doc.nodes[node].kind != .String {
		return "", false
	}
	txt, owned, st := tape.decode_text(doc, doc.nodes[node], nil, alloc)
	if st != .Ok {
		if owned != nil { delete(owned, alloc) }
		return "", false
	}
	if owned != nil {
		if len(txt) == 0 {
			delete(owned, alloc)
			return "", true
		}
		if raw_data(txt) == raw_data(owned) {
			if len(txt) == len(owned) {
				return txt, true
			}
			if shrunk, rerr := runtime.mem_resize(raw_data(owned), len(owned), len(txt), 1, alloc); rerr == nil && len(shrunk) == len(txt) {
				return string(shrunk), true
			}
		}
		cl, cerr := strings.clone(txt, alloc)
		delete(owned, alloc)
		return cl, cerr == nil
	}
	cl, cerr := strings.clone(txt, alloc)
	return cl, cerr == nil
}

@(private = "file", optimization_mode = "favor_size")
decode_int_text :: proc(doc: ^tape.Document, node: tape.Node_Index, allow_neg: bool, buf: []u8) -> (txt: string, ok: bool) {
	if int(node) < 0 || int(node) >= len(doc.nodes) || doc.nodes[node].kind != .Number {
		return "", false
	}
	fits: bool
	txt, fits = tape.node_text(doc, node, buf)
	if !fits || len(txt) == 0 {
		return "", false
	}
	start := 1 if (allow_neg && txt[0] == '-') else 0
	if start >= len(txt) {
		return "", false
	}
	for b in transmute([]u8)txt[start:] {
		if b < '0' || b > '9' {
			return "", false
		}
	}
	return txt, true
}

@(private, optimization_mode = "favor_size")
decode_node_u64 :: proc(doc: ^tape.Document, node: tape.Node_Index) -> (val: u64, ok: bool) {
	buf: [64]u8
	txt := decode_int_text(doc, node, false, buf[:]) or_return
	return strconv.parse_u64_of_base(txt, 10)
}

@(private, optimization_mode = "favor_size")
decode_node_i64 :: proc(doc: ^tape.Document, node: tape.Node_Index) -> (val: i64, ok: bool) {
	buf: [64]u8
	txt := decode_int_text(doc, node, true, buf[:]) or_return
	return strconv.parse_i64_of_base(txt, 10)
}

@(private, optimization_mode = "favor_size")
decode_node_bool :: proc(doc: ^tape.Document, node: tape.Node_Index) -> (val: bool, ok: bool) {
	if int(node) < 0 || int(node) >= len(doc.nodes) {
		return false, false
	}
	#partial switch doc.nodes[node].kind {
	case .True:  return true, true
	case .False: return false, true
	}
	return false, false
}

@(private, optimization_mode = "favor_size")
encode_node_json :: proc(doc: ^tape.Document, node: tape.Node_Index, alloc: runtime.Allocator) -> (raw: []u8, ok: bool) {
	out, _, werr := engine.write(doc, engine.spec_of_id(.Json), {node = node}, alloc)
	if werr != nil {
		delete(out, alloc)
		return nil, false
	}
	return out, true
}

@(private = "file", optimization_mode = "favor_size")
extract_id_raw :: proc(doc: ^tape.Document, node: tape.Node_Index, alloc: runtime.Allocator) -> (raw: string, ok: bool) {
	if int(node) < 0 || int(node) >= len(doc.nodes) {
		return "", false
	}
	k := doc.nodes[node].kind
	if k != .String && k != .Number {
		return "", false
	}
	if k == .Number {
		if _, iok := decode_node_i64(doc, node); !iok {
			if _, uok := decode_node_u64(doc, node); !uok {
				return "", false
			}
		}
	}
	b, bok := encode_node_json(doc, node, alloc)
	if !bok { return "", false }
	return string(b), true
}

@(private = "file", optimization_mode = "favor_size")
clamp_cap :: proc "contextless" (server_cap, req_val: $T) -> T {
	if server_cap > 0 && req_val > 0 { return min(server_cap, req_val) }
	if server_cap > 0 { return server_cap }
	return req_val
}

@(private = "file", rodata)
SERVE_BUDGET_FIELDS := [?]Serve_Field_Bit{
	{"max_steps",       1 << 0},
	{"max_memory",      1 << 1},
	{"max_depth",       1 << 2},
	{"max_nodes",       1 << 3},
	{"expansion_limit", 1 << 4},
}

@(private, optimization_mode = "favor_size")
parse_budget_obj :: proc(doc: ^tape.Document, node: tape.Node_Index, server_cap: tape.Budget, alloc: runtime.Allocator) -> (eff: tape.Budget, err_msg: string) {
	if doc.nodes[node].kind != .Object {
		return {}, strings.clone(`"budget" must be a JSON object`, alloc)
	}
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, node, alloc, .Group)
	if cerr != nil {
		return {}, strings.clone(`failed to read "budget" object`, alloc)
	}
	defer tape.destroy_children(&ch)

	req: tape.Budget
	seen: u32
	for {
		ck, cv, p := tape.next_child(r, &ch, .Group)
		if p != .Found { break }
		kname, kok := decode_node_str(doc, ck, alloc)
		if !kok {
			return {}, strings.clone(`invalid key in "budget"`, alloc)
		}
		defer delete(kname, alloc)

		bit, matched, dup := serve_match_field_bit(SERVE_BUDGET_FIELDS[:], &seen, kname)
		if !matched {
			return {}, fmt.aprintf(`unknown budget field %q`, kname, allocator = alloc)
		}
		if dup {
			return {}, fmt.aprintf(`duplicate budget field %q`, kname, allocator = alloc)
		}

		v, vok := decode_node_u64(doc, cv)
		if !vok || v == 0 || ((bit == (1 << 2) || bit == (1 << 3)) && v > u64(max(u32))) {
			return {}, fmt.aprintf(`budget field %q must be a positive integer`, kname, allocator = alloc)
		}
		switch bit {
		case 1 << 0: req.steps = v
		case 1 << 1: req.memory = v
		case 1 << 2: req.depth = u32(v)
		case 1 << 3: req.nodes = u32(v)
		case 1 << 4: req.expansion = v
		}
	}
	return {
		depth     = clamp_cap(server_cap.depth, req.depth),
		nodes     = clamp_cap(server_cap.nodes, req.nodes),
		memory    = clamp_cap(server_cap.memory, req.memory),
		steps     = clamp_cap(server_cap.steps, req.steps),
		expansion = clamp_cap(server_cap.expansion, req.expansion),
	}, ""
}

@(private, optimization_mode = "favor_size")
parse_dups_str :: proc(s: string) -> (tape.Duplicates, bool) {
	if idx, ok := choice_idx(s, DUPS_CHOICES[:]); ok {
		return tape.Duplicates(idx), true
	}
	return .Default, false
}

@(private, optimization_mode = "favor_size")
parse_draft_str :: proc(s: string) -> (schema.Draft, bool) {
	if idx, ok := choice_idx(s, SCHEMA_DRAFT_CHOICES[:]); ok {
		return schema.Draft(idx), true
	}
	return .D2020_12, false
}

@(private, optimization_mode = "favor_size")
parse_schema_fmt :: proc(s: string) -> (Serve_Schema_Fmt, bool) {
	switch s {
	case "json": return .Json, true
	case "yaml": return .Yaml, true
	case "ddl":  return .Ddl, true
	case "xsd":  return .Xsd, true
	case "dtd":  return .Dtd, true
	}
	return .Json, false
}

@(private, optimization_mode = "favor_size")
extract_schema_source_str :: proc(
	doc: ^tape.Document,
	node: tape.Node_Index,
	sfmt: Serve_Schema_Fmt,
	field_name: string,
	alloc: runtime.Allocator,
) -> (src: string, err_code, err_msg: string) {
	sk := doc.nodes[node].kind
	if sk == .String {
		s, sok := decode_node_str(doc, node, alloc)
		if !sok {
			return "", "INVALID_REQUEST", fmt.aprintf("failed to decode %q", field_name, allocator = alloc)
		}
		return s, "", ""
	}
	if sk == .Object || sk == .True || sk == .False {
		if sfmt != .Json {
			return "", "INVALID_REQUEST", fmt.aprintf("non-JSON schema_format requires string %q", field_name, allocator = alloc)
		}
		raw, rok := encode_node_json(doc, node, alloc)
		if !rok {
			return "", "INTERNAL_ERROR", fmt.aprintf("failed to encode %q", field_name, allocator = alloc)
		}
		return string(raw), "", ""
	}
	return "", "INVALID_REQUEST", fmt.aprintf("%q must be a string, object, or boolean", field_name, allocator = alloc)
}

@(private, optimization_mode = "favor_size")
serve_prepare_file_bytes :: proc(
	fbytes_in: []u8,
	from_spec: engine.Spec,
	budget: tape.Budget,
	read_alloc, err_alloc: runtime.Allocator,
) -> (
	raw: []u8,
	err_code, err_msg: string,
) {
	fbytes := fbytes_in
	no_ratio := budget.expansion > SERVE_DEFAULT_EXPANSION
	eff, _, owned_eff, derr := engine.maybe_decompress(fbytes, from_spec, {max_output = engine.decompress_limit(budget), no_ratio_cap = no_ratio}, read_alloc)
	if derr != .None {
		delete(fbytes, read_alloc)
		switch derr {
		case .None:
		case .Limit_Exceeded: return nil, "BUDGET_EXCEEDED", strings.clone("decompression limit exceeded", err_alloc)
		case .Out_Of_Memory:  return nil, "BUDGET_EXCEEDED" if budget.memory > 0 else "INTERNAL_ERROR", strings.clone("out of memory decompressing file", err_alloc)
		case .Unsupported:    return nil, "UNSUPPORTED_FORMAT", strings.clone("unsupported compressed file", err_alloc)
		case .Invalid:        return nil, "PARSE_ERROR", strings.clone("invalid compressed file", err_alloc)
		}
	}
	if owned_eff {
		delete(fbytes, read_alloc)
		fbytes = eff
	}
	if fe, fok := engine.entry_of_spec(from_spec); fok && !fe.binary {
		dec_bytes, _, owned_dec, _, eerr := engine.maybe_transcode_to_utf8(fbytes, from_spec, .Auto, {max_output_bytes = budget.memory}, read_alloc)
		if eerr.kind == .None && owned_dec {
			delete(fbytes, read_alloc)
			fbytes = dec_bytes
		}
	}
	return fbytes, "", ""
}

@(private, optimization_mode = "favor_size")
resolve_input_data :: proc(
	srv: ^Serve_State,
	doc: ^tape.Document,
	has_data: bool,
	data_node: tape.Node_Index,
	has_file: bool,
	file_path: string,
	has_from: bool,
	from_spec: engine.Spec,
	string_is_raw_when_no_from: bool,
	budget: tape.Budget,
	read_alloc, err_alloc: runtime.Allocator,
	data_field := "data",
	file_field := "file",
) -> (
	raw: []u8,
	err_code, err_msg: string,
) {
	if has_data && has_file {
		return nil, "INVALID_REQUEST", fmt.aprintf("%q and %q are mutually exclusive", data_field, file_field, allocator = err_alloc)
	}
	if !has_data && !has_file {
		return nil, "INVALID_REQUEST", fmt.aprintf("missing required %q field", data_field, allocator = err_alloc)
	}
	if has_file {
		fbytes, fcode, fmsg := serve_read_contained_file(srv, file_path, budget, read_alloc, err_alloc)
		if fcode != "" { return nil, fcode, fmsg }
		return serve_prepare_file_bytes(fbytes, from_spec, budget, read_alloc, err_alloc)
	}

	fe, _ := engine.entry_of_spec(from_spec)
	if fe.binary {
		return nil, "UNSUPPORTED_FORMAT", fmt.aprintf("binary input format requires --allow-files and %q", file_field, allocator = err_alloc)
	}
	dk := doc.nodes[data_node].kind
	if dk == .String && (has_from || string_is_raw_when_no_from) {
		s, sok := decode_node_str(doc, data_node, read_alloc)
		if !sok {
			return nil, "BUDGET_EXCEEDED" if budget.memory > 0 else "INVALID_REQUEST", fmt.aprintf("failed to decode %q string", data_field, allocator = err_alloc)
		}
		return transmute([]u8)s, "", ""
	}
	if dk != .String && has_from && fe.id != .Json {
		return nil, "INVALID_REQUEST", fmt.aprintf(`%q must be a string when "from" is %q`, data_field, fe.name, allocator = err_alloc)
	}
	b, bok := encode_node_json(doc, data_node, read_alloc)
	if !bok {
		return nil, "BUDGET_EXCEEDED" if budget.memory > 0 else "INTERNAL_ERROR", fmt.aprintf("failed to encode %q", data_field, allocator = err_alloc)
	}
	return b, "", ""
}

@(private, optimization_mode = "favor_size")
serve_resolve_input_or_err :: proc(
	srv: ^Serve_State,
	doc: ^tape.Document,
	has_data: bool,
	data_node: tape.Node_Index,
	has_file: bool,
	file_path: string,
	has_from: bool,
	from_spec: engine.Spec,
	string_is_raw_when_no_from: bool,
	budget: tape.Budget,
	w: ^Serve_Writer,
	id_raw: string,
	read_alloc, err_alloc: runtime.Allocator,
	data_field := "data",
	file_field := "file",
) -> (raw: []u8, ok: bool) {
	raw_data, dec_code, dec_msg := resolve_input_data(srv, doc, has_data, data_node, has_file, file_path, has_from, from_spec, string_is_raw_when_no_from, budget, read_alloc, err_alloc, data_field, file_field)
	if dec_code != "" {
		defer delete(dec_msg, err_alloc)
		serve_write_error(w, id_raw, dec_code, dec_msg, alloc = err_alloc)
		return nil, false
	}
	return raw_data, true
}

@(private, optimization_mode = "favor_size")
format_tape_err_for_serve :: proc(src: []u8, err: tape.Error, sp: engine.Spec, alloc: runtime.Allocator) -> (code, msg: string, line, col: u64) {
	if err == nil {
		return "PARSE_ERROR", strings.clone("parse error", alloc), 0, 0
	}
	if _, is_oom := err.(runtime.Allocator_Error); is_oom {
		return "BUDGET_EXCEEDED", strings.clone("memory limit exceeded", alloc), 0, 0
	}
	err_buf: [512]u8
	note_buf: [1024]u8
	at, m, _, has_place := tape_error_parts(src, err, sp, &err_buf, &note_buf)
	if _, is_ex := err.(tape.Exceeded); is_ex {
		return "BUDGET_EXCEEDED", strings.clone(m if m != "" else "budget exceeded", alloc), 0, 0
	}
	fe, fe_ok := engine.entry_of_spec(sp)
	if has_place && fe_ok && !fe.binary && len(src) > 0 {
		pl := tape.offset_place(src, nil, min(at, u64(len(src))))
		line, col = pl.line, pl.col
	}
	return "PARSE_ERROR", strings.clone(m if m != "" else "parse error", alloc), line, col
}

// ---- Request dispatch

@(private, optimization_mode = "favor_size")
serve_handle_request :: proc(srv: ^Serve_State, line: []u8, w: ^Serve_Writer, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	alloc := srv.lalloc
	sync.atomic_add(&srv.total_requests, 1)

	if len(bytes.trim_space(line)) == 0 {
		serve_write_error(w, "", "INVALID_JSON", "empty request line", 1, 1, alloc)
		return
	}

	// Parse outer NDJSON frame with `.All` so inline `data` preserves duplicate keys if requested.
	parse_budget := tape.Budget{
		depth  = max(srv.budget.depth, 128) if srv.budget.depth > 0 else 0,
		memory = srv.budget.memory,
	}
	doc, berr := engine.build(line, engine.spec_of_id(.Json), {dups = .All, budget = parse_budget, seed = tape.random_seed()}, alloc)
	if berr != nil {
		tc, tm, tl, tcol := format_tape_err_for_serve(line, berr, engine.spec_of_id(.Json), alloc)
		defer delete(tm, alloc)
		code := "BUDGET_EXCEEDED" if tc == "BUDGET_EXCEEDED" else "INVALID_JSON"
		serve_write_error(w, "", code, tm, tl, tcol, alloc)
		return
	}
	defer tape.destroy_document(&doc)

	if len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		serve_write_error(w, "", "INVALID_REQUEST", "request must be a JSON object", alloc = alloc)
		return
	}

	r := tape.Reader{doc = &doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .Group)
	if cerr != nil {
		serve_write_error(w, "", "INVALID_REQUEST", "failed to inspect request object", alloc = alloc)
		return
	}
	id_raw := ""
	op_str := ""
	has_id, has_op := false, false
	extra_fields := false
	id_invalid, op_invalid := false, false
	dup_id, dup_op := false, false
	for {
		ck, cv, p := tape.next_child(r, &ch, .Group)
		if p != .Found { break }
		k, kok := decode_node_str(&doc, ck, alloc)
		if !kok { continue }
		if k == "id" {
			if has_id {
				dup_id = true
			} else {
				has_id = true
				raw, iok := extract_id_raw(&doc, cv, alloc)
				if iok { id_raw = raw } else { id_invalid = true }
			}
		} else if k == "op" {
			if has_op {
				dup_op = true
			} else {
				has_op = true
				s, sok := decode_node_str(&doc, cv, alloc)
				if sok { op_str = s } else { op_invalid = true }
			}
		} else {
			extra_fields = true
		}
		delete(k, alloc)
	}
	tape.destroy_children(&ch)
	defer {
		delete(id_raw, alloc)
		delete(op_str, alloc)
	}

	if dup_id {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `duplicate field "id"`, alloc = alloc)
		return
	}
	if id_invalid {
		serve_write_error(w, "", "INVALID_REQUEST", `"id" must be a string or integer`, alloc = alloc)
		return
	}
	if dup_op {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `duplicate field "op"`, alloc = alloc)
		return
	}
	if !has_op {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "op" field`, alloc = alloc)
		return
	}
	if op_invalid {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"op" must be a string`, alloc = alloc)
		return
	}

	switch op_str {
	case "query", "check", "fmt", "inspect", "diff", "edit":
		if !serve_check_cancel_timeout(w, id_raw, op_str, alloc, req_cancel, req_timed_out) {
			return
		}
	}

	switch op_str {
	case "ping", "stats":
		if extra_fields {
			serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, "unknown field for op %q", op_str)
			return
		}
		if op_str == "ping" {
			handle_ping(w, id_raw, alloc)
		} else {
			handle_stats(srv, w, id_raw, alloc)
		}
	case "compile":
		handle_compile(srv, &doc, w, id_raw, alloc)
	case "query":
		handle_query(srv, &doc, w, id_raw, alloc, req_cancel, req_timed_out)
	case "check":
		handle_check(srv, &doc, w, id_raw, alloc, req_cancel, req_timed_out)
	case "fmt":
		handle_fmt(srv, &doc, w, id_raw, alloc)
	case "inspect":
		handle_inspect(srv, &doc, w, id_raw, alloc)
	case "diff":
		handle_diff(srv, &doc, w, id_raw, alloc)
	case "edit":
		handle_edit(srv, &doc, w, id_raw, alloc, req_cancel, req_timed_out)
	case:
		serve_write_errorf(w, id_raw, "UNKNOWN_OP", alloc, "unknown op %q", op_str)
	}
}

@(private, optimization_mode = "favor_size")
serve_field_str :: proc(doc: ^tape.Document, cv: tape.Node_Index, name: string, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) -> (string, bool) {
	s, ok := decode_node_str(doc, cv, alloc)
	if !ok {
		serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, "%q must be a string", name)
		return "", false
	}
	return s, true
}

@(private, optimization_mode = "favor_size")
serve_field_nonempty_str :: proc(doc: ^tape.Document, cv: tape.Node_Index, name: string, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) -> (string, bool) {
	s, ok := serve_field_str(doc, cv, name, w, id_raw, alloc)
	if !ok { return "", false }
	if len(s) == 0 {
		delete(s, alloc)
		serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, "%q must be a non-empty string", name)
		return "", false
	}
	return s, true
}

@(private, optimization_mode = "favor_size")
serve_field_bool :: proc(doc: ^tape.Document, cv: tape.Node_Index, name: string, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) -> (bool, bool) {
	b, ok := decode_node_bool(doc, cv)
	if !ok {
		serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, "%q must be a boolean", name)
		return false, false
	}
	return b, true
}

@(private, optimization_mode = "favor_size")
serve_field_dups :: proc(doc: ^tape.Document, cv: tape.Node_Index, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) -> (tape.Duplicates, bool) {
	s, sok := serve_field_str(doc, cv, "dups", w, id_raw, alloc)
	if !sok { return .Default, false }
	defer delete(s, alloc)
	dv, dok := parse_dups_str(s)
	if !dok {
		serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, "invalid dups policy %q", s)
		return .Default, false
	}
	return dv, true
}

@(private, optimization_mode = "favor_size")
serve_field_schema_fmt :: proc(doc: ^tape.Document, cv: tape.Node_Index, name: string, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) -> (Serve_Schema_Fmt, bool) {
	s, sok := serve_field_str(doc, cv, name, w, id_raw, alloc)
	if !sok { return .Json, false }
	defer delete(s, alloc)
	sf, sfok := parse_schema_fmt(s)
	if !sfok {
		serve_write_errorf(w, id_raw, "UNSUPPORTED_FORMAT", alloc, "unsupported schema_format %q", s)
		return .Json, false
	}
	return sf, true
}

@(private, optimization_mode = "favor_size")
serve_field_draft :: proc(doc: ^tape.Document, cv: tape.Node_Index, name: string, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) -> (schema.Draft, bool) {
	s, sok := serve_field_str(doc, cv, name, w, id_raw, alloc)
	if !sok { return .D2020_12, false }
	defer delete(s, alloc)
	dv, dok := parse_draft_str(s)
	if !dok {
		serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, "invalid schema draft %q", s)
		return .D2020_12, false
	}
	return dv, true
}

@(private, optimization_mode = "favor_size")
serve_cache_take_key :: proc(
	srv: ^Serve_State,
	key_str: string,
	want_kinds: bit_set[Serve_Cache_Kind],
	miss_msg, wrong_msg: string,
	w: ^Serve_Writer,
	id_raw: string,
	alloc: runtime.Allocator,
) -> (entry: ^Serve_Cache_Entry, ok: bool) {
	hit, found := serve_cache_get_by_key(&srv.cache, key_str)
	if !found {
		serve_write_error(w, id_raw, "CACHE_MISS", miss_msg, alloc = alloc)
		return nil, false
	}
	if hit.kind not_in want_kinds {
		serve_cache_entry_release(hit)
		serve_write_error(w, id_raw, "INVALID_REQUEST", wrong_msg, alloc = alloc)
		return nil, false
	}
	return hit, true
}

@(private, optimization_mode = "favor_size")
serve_resolve_budget :: proc(srv: ^Serve_State, doc: ^tape.Document, has_budget: bool, budget_node: tape.Node_Index, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) -> (tape.Budget, bool) {
	if !has_budget { return srv.budget, true }
	b, berr := parse_budget_obj(doc, budget_node, srv.budget, alloc)
	if berr != "" {
		defer delete(berr, alloc)
		serve_write_error(w, id_raw, "INVALID_REQUEST", berr, alloc = alloc)
		return {}, false
	}
	return b, true
}

// ---- Shared connection slot & NDJSON framing helpers (Unix sockets + Windows named pipes)

@(private)
Serve_Conn_Slot :: struct {
	srv:             ^Serve_State,
	handle:          uintptr, // posix.FD on Unix, windows.HANDLE on Windows
	th:              ^thread.Thread,
	in_use:          bool,
	done:            i32,
	req_mu:          sync.Mutex, // serializes deadline/cancel transitions between worker and main loop
	req_active:      bool,
	req_cancel:      u32,
	req_timed_out:   u32,
	req_deadline_ns: i64,
}

@(private, optimization_mode = "favor_size")
serve_dispatch_slot_line :: proc(slot: ^Serve_Conn_Slot, line: []u8, w: ^Serve_Writer) {
	srv := slot.srv
	{
		sync.mutex_lock(&slot.req_mu)
		defer sync.mutex_unlock(&slot.req_mu)
		sync.atomic_store(&slot.req_timed_out, 0)
		sync.atomic_store(&slot.req_cancel, sync.atomic_load(&srv.cancel))
		if srv.request_timeout_ms > 0 {
			now := time.tick_now()._nsec
			max_add := max(i64) - now if now >= 0 else max(i64)
			dur := i64(min(srv.request_timeout_ms, u64(max_add) / 1_000_000)) * 1_000_000
			slot.req_deadline_ns = now + dur
		} else {
			slot.req_deadline_ns = 0
		}
		slot.req_active = true
	}
	defer {
		sync.mutex_lock(&slot.req_mu)
		slot.req_active = false
		slot.req_deadline_ns = 0
		sync.mutex_unlock(&slot.req_mu)
	}
	serve_handle_request(srv, line, w, &slot.req_cancel, &slot.req_timed_out)
}

@(private, optimization_mode = "favor_size")
serve_check_slot_deadlines :: proc(srv: ^Serve_State, slots: []Serve_Conn_Slot) {
	now := time.tick_now()._nsec
	srv_cancelled := sync.atomic_load(&srv.cancel) != 0
	for &s in slots {
		if !s.in_use || sync.atomic_load(&s.done) != 0 {
			continue
		}
		sync.mutex_lock(&s.req_mu)
		if srv_cancelled {
			sync.atomic_store(&s.req_cancel, 1)
		} else if s.req_active && s.req_deadline_ns > 0 && now >= s.req_deadline_ns {
			sync.atomic_store(&s.req_timed_out, 1)
			sync.atomic_store(&s.req_cancel, 1)
		}
		sync.mutex_unlock(&s.req_mu)
	}
}

@(private, optimization_mode = "favor_size")
serve_reap_done_slots :: proc(slots: []Serve_Conn_Slot, invalid_handle: uintptr) {
	for &s in slots {
		if s.in_use && sync.atomic_load(&s.done) != 0 {
			if s.th != nil {
				thread.join(s.th)
				thread.destroy(s.th)
			}
			s.th = nil
			s.handle = invalid_handle
			s.in_use = false
			s.done = 0
		}
	}
}

@(private, optimization_mode = "favor_size")
serve_find_free_slot :: proc(slots: []Serve_Conn_Slot) -> ^Serve_Conn_Slot {
	for &s in slots {
		if !s.in_use {
			return &s
		}
	}
	return nil
}

@(private, optimization_mode = "favor_size")
serve_shutdown_slots :: proc(srv: ^Serve_State, slots: []Serve_Conn_Slot) {
	sync.atomic_store(&srv.cancel, 1)
	serve_check_slot_deadlines(srv, slots)
	for &s in slots {
		if s.in_use && s.th != nil {
			thread.join(s.th)
			thread.destroy(s.th)
			s.th = nil
			s.in_use = false
		}
	}
}

@(private, optimization_mode = "favor_size")
serve_conn_aborted :: proc(srv: ^Serve_State) -> bool {
	return (!srv.ignore_global_stop && serve_is_stopped()) || sync.atomic_load(&srv.cancel) != 0
}

@(private, optimization_mode = "favor_size")
serve_conn_timed_out :: proc(srv: ^Serve_State, start: time.Tick) -> bool {
	return srv.conn_timeout_ms > 0 && time.tick_since(start) >= time.Duration(srv.conn_timeout_ms) * time.Millisecond
}

@(private, optimization_mode = "favor_size")
serve_announce_listening :: proc(stderr_w: io.Writer, endpoint: string) {
	if stderr_w.procedure == nil { return }
	fmt.wprintf(stderr_w, "listening on %s\n", endpoint)
	if f, has_f := io.to_flusher(stderr_w); has_f {
		_ = io.flush(f)
	}
}

@(private, optimization_mode = "favor_size")
serve_alloc_slots :: proc(srv: ^Serve_State, invalid_handle: uintptr, stderr_w: io.Writer) -> ([]Serve_Conn_Slot, bool) {
	slots, serr := make([]Serve_Conn_Slot, srv.max_conns, srv.lalloc)
	if serr != nil {
		fmt.wprintln(stderr_w, "stury: error: out of memory")
		return nil, false
	}
	for &s in slots {
		s.handle = invalid_handle
	}
	return slots, true
}

@(private, optimization_mode = "favor_size")
serve_loop_tick :: proc(srv: ^Serve_State, slots: []Serve_Conn_Slot, invalid_handle: uintptr, last_activity: ^time.Tick) -> bool {
	serve_reap_done_slots(slots, invalid_handle)
	serve_check_slot_deadlines(srv, slots)
	if sync.atomic_load(&srv.active_conns) > 0 {
		last_activity^ = time.tick_now()
		return true
	}
	return !(srv.idle_timeout_ms > 0 && time.tick_since(last_activity^) >= time.Duration(srv.idle_timeout_ms) * time.Millisecond)
}

@(private, optimization_mode = "favor_size")
serve_spawn_conn :: proc(srv: ^Serve_State, slot: ^Serve_Conn_Slot, handle: uintptr, worker: thread.Thread_Proc, invalid_handle: uintptr, last_activity: ^time.Tick) -> bool {
	slot^ = {srv = srv, handle = handle, in_use = true}
	sync.atomic_add(&srv.active_conns, 1)
	th := thread.create(worker)
	if th == nil {
		sync.atomic_sub(&srv.active_conns, 1)
		slot.handle = invalid_handle
		slot.in_use = false
		return false
	}
	th.data = slot
	slot.th = th
	last_activity^ = time.tick_now()
	thread.start(th)
	return true
}

@(private)
Serve_Read_Status :: enum u8 {
	Data,
	Retry,
	Eof,
	Error,
}

@(private)
Serve_Read_Fn :: #type proc(ctx: rawptr, dst: []u8, idle_start: time.Tick) -> (n: int, st: Serve_Read_Status)

@(private, optimization_mode = "favor_size")
serve_conn_read_loop :: proc(slot: ^Serve_Conn_Slot, writer: ^Serve_Writer, read_fn: Serve_Read_Fn, read_ctx: rawptr) {
	srv := slot.srv
	buf := make([dynamic]u8, 0, 4096, srv.lalloc)
	defer delete(buf)
	tmp: [4096]u8
	idle_start := time.tick_now()
	for !writer.failed && !serve_conn_aborted(srv) {
		n, st := read_fn(read_ctx, tmp[:], idle_start)
		switch st {
		case .Retry:
			continue
		case .Error:
			return
		case .Eof:
			serve_conn_flush_eof(slot, buf[:], writer)
			return
		case .Data:
			idle_start = time.tick_now()
			if !serve_conn_feed_chunk(slot, &buf, tmp[:n], writer) {
				return
			}
		}
	}
}

@(private = "file")
SERVE_REQ_TOO_LARGE_MSG :: "request exceeds --max-request-bytes limit"

// Bounded prefix scan to recover a top-level string or integer `"id"` from an oversized
// request without buffering or full JSON parsing. Scans at most 4096 bytes.
@(private = "file", optimization_mode = "favor_size")
serve_extract_id_prefix :: proc(a: []u8, b: []u8 = nil) -> (out: [256]u8, n: int) {
	MAX_SCAN :: 4096
	total := min(len(a) + len(b), MAX_SCAN)
	byte_at :: proc "contextless" (a, b: []u8, i: int) -> u8 {
		return a[i] if i < len(a) else b[i - len(a)]
	}
	skip_ws :: proc "contextless" (a, b: []u8, i, total: int) -> int {
		j := i
		for j < total {
			c := byte_at(a, b, j)
			if c != ' ' && c != '\t' && c != '\r' && c != '\n' { break }
			j += 1
		}
		return j
	}
	i := skip_ws(a, b, 0, total)
	if i >= total || byte_at(a, b, i) != '{' { return }
	i += 1
	for i < total {
		i = skip_ws(a, b, i, total)
		if i >= total { return }
		c := byte_at(a, b, i)
		if c == '}' { return }
		if c == ',' { i += 1; continue }
		if c != '"' { return }
		// Scan top-level object key string.
		i += 1
		is_id := false
		if i + 2 < total && byte_at(a, b, i) == 'i' && byte_at(a, b, i + 1) == 'd' && byte_at(a, b, i + 2) == '"' {
			is_id = true
			i += 3
		} else {
			for i < total {
				ch := byte_at(a, b, i)
				i += 1
				if ch == '\\' {
					if i < total { i += 1 }
				} else if ch == '"' {
					break
				}
			}
		}
		i = skip_ws(a, b, i, total)
		if i >= total || byte_at(a, b, i) != ':' { return }
		i = skip_ws(a, b, i + 1, total)
		if i >= total { return }
		val_start := i
		vc := byte_at(a, b, i)
		if is_id {
			if vc == '"' {
				i += 1
				closed := false
				for i < total {
					ch := byte_at(a, b, i)
					i += 1
					if ch < 0x20 { return }
					if ch == '\\' {
						if i >= total { return }
						esc := byte_at(a, b, i)
						i += 1
						switch esc {
						case '"', '\\', '/', 'b', 'f', 'n', 'r', 't':
						case 'u':
							if i + 4 > total { return }
							for j in 0 ..< 4 {
								h := byte_at(a, b, i + j)
								if !((h >= '0' && h <= '9') || (h >= 'a' && h <= 'f') || (h >= 'A' && h <= 'F')) { return }
							}
							i += 4
						case:
							return
						}
					} else if ch == '"' {
						closed = true
						break
					}
				}
				if !closed { return }
				vlen := i - val_start
				if vlen > len(out) { return }
				for k in 0 ..< vlen { out[k] = byte_at(a, b, val_start + k) }
				return out, vlen
			}
			if vc == '-' || (vc >= '0' && vc <= '9') {
				if vc == '-' { i += 1 }
				digs := 0
				for i < total {
					ch := byte_at(a, b, i)
					if ch < '0' || ch > '9' { break }
					digs += 1
					i += 1
				}
				if digs == 0 || i >= total { return }
				nxt := byte_at(a, b, i)
				if nxt != ',' && nxt != '}' && nxt != ' ' && nxt != '\t' && nxt != '\r' && nxt != '\n' { return }
				vlen := i - val_start
				if vlen > len(out) { return }
				for k in 0 ..< vlen { out[k] = byte_at(a, b, val_start + k) }
				return out, vlen
			}
			return
		}
		// Skip non-id value to check subsequent top-level fields.
		if vc == '"' {
			i += 1
			for i < total {
				ch := byte_at(a, b, i)
				i += 1
				if ch == '\\' {
					if i < total { i += 1 }
				} else if ch == '"' {
					break
				}
			}
		} else if vc == '{' || vc == '[' {
			d := 1
			i += 1
			for i < total && d > 0 {
				ch := byte_at(a, b, i)
				i += 1
				if ch == '"' {
					for i < total {
						sc := byte_at(a, b, i)
						i += 1
						if sc == '\\' {
							if i < total { i += 1 }
						} else if sc == '"' {
							break
						}
					}
				} else if ch == '{' || ch == '[' {
					d += 1
				} else if ch == '}' || ch == ']' {
					d -= 1
				}
			}
			if d > 0 { return }
		} else {
			for i < total {
				ch := byte_at(a, b, i)
				if ch == ',' || ch == '}' || ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' { break }
				i += 1
			}
		}
	}
	return
}

@(private = "file", optimization_mode = "favor_size")
serve_dispatch_trimmed_line :: proc(slot: ^Serve_Conn_Slot, line: []u8, w: ^Serve_Writer) -> bool {
	srv := slot.srv
	l := line[:len(line) - 1] if (len(line) > 0 && line[len(line) - 1] == '\r') else line
	if u64(len(l)) > srv.max_request_bytes {
		id_buf, id_n := serve_extract_id_prefix(l)
		serve_write_error(w, string(id_buf[:id_n]), "REQUEST_TOO_LARGE", SERVE_REQ_TOO_LARGE_MSG, alloc = srv.lalloc)
		return false
	}
	serve_dispatch_slot_line(slot, l, w)
	return !w.failed
}

@(private, optimization_mode = "favor_size")
serve_conn_flush_eof :: proc(slot: ^Serve_Conn_Slot, buf: []u8, w: ^Serve_Writer) {
	if len(buf) == 0 { return }
	_ = serve_dispatch_trimmed_line(slot, buf, w)
}

@(private, optimization_mode = "favor_size")
serve_conn_feed_chunk :: proc(slot: ^Serve_Conn_Slot, buf: ^[dynamic]u8, chunk: []u8, w: ^Serve_Writer) -> bool {
	srv := slot.srv
	max_req := srv.max_request_bytes

	// Check framing overflow before appending unbounded bytes.
	nl_in_chunk := bytes.index_byte(chunk, '\n')
	if nl_in_chunk < 0 && u64(len(buf^)) + u64(len(chunk)) > max_req {
		id_buf, id_n := serve_extract_id_prefix(buf^[:], chunk)
		serve_write_error(w, string(id_buf[:id_n]), "REQUEST_TOO_LARGE", SERVE_REQ_TOO_LARGE_MSG, alloc = srv.lalloc)
		return false
	}
	if _, aerr := append(buf, ..chunk); aerr != nil {
		serve_write_error(w, "", "INTERNAL_ERROR", "out of memory reading request", alloc = srv.lalloc)
		return false
	}
	if nl_in_chunk < 0 {
		return true
	}

	for {
		nl := bytes.index_byte(buf^[:], '\n')
		if nl < 0 {
			if u64(len(buf^)) > max_req {
				id_buf, id_n := serve_extract_id_prefix(buf^[:])
				serve_write_error(w, string(id_buf[:id_n]), "REQUEST_TOO_LARGE", SERVE_REQ_TOO_LARGE_MSG, alloc = srv.lalloc)
				return false
			}
			break
		}
		if !serve_dispatch_trimmed_line(slot, buf^[:nl], w) {
			return false
		}
		rem := len(buf^) - (nl + 1)
		if rem > 0 {
			copy(buf^[:rem], buf^[nl + 1:])
			resize(buf, rem)
		} else if cap(buf^) > 64 << 10 {
			delete(buf^)
			buf^ = make([dynamic]u8, 0, 4096, srv.lalloc)
		} else {
			clear(buf)
		}
		if serve_conn_aborted(srv) {
			return false
		}
	}
	return true
}
