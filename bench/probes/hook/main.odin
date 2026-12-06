package hook_probe

import "base:runtime"
import "core:fmt"
import "core:strings"
import bench "bench:harness"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

KEY_COUNT :: 64
RESULT_COUNT :: 256
PIECE_DEPTH :: 16
OPEN_KEYS_LARGE :: 96

@(rodata)
MOCK_FMT := tape.Format{
	name   = "mock",
	decode = mock_decode,
	room   = mock_room,
}

mock_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	_ = src
	return int(t.n)
}

mock_decode :: proc "contextless" (src: []u8, t: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
	_ = buf
	return string(src[t.lo:][:t.n]), true
}

// Fast bump-only mock backing so `Memory_Budget` benchmarks measure budget logic rather than system malloc.
Mock_Backing :: struct {
	buf: [64 * 1024]u8,
	off: int,
}

mock_backing_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	_ = alignment
	_ = old_memory
	_ = old_size
	_ = loc
	b := (^Mock_Backing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size <= 0 {
			return nil, nil
		}
		if b.off + size > len(b.buf) {
			b.off = 0
		}
		lo := b.off
		b.off += size
		return b.buf[lo:b.off], nil
	case .Resize, .Resize_Non_Zeroed:
		if size <= 0 {
			return nil, nil
		}
		if b.off + size > len(b.buf) {
			b.off = 0
		}
		lo := b.off
		b.off += size
		return b.buf[lo:b.off], nil
	case .Free:
		return nil, nil
	case .Free_All:
		b.off = 0
		return nil, nil
	}
	return nil, nil
}

mock_backing_allocator :: proc "contextless" (b: ^Mock_Backing) -> runtime.Allocator {
	return {mock_backing_proc, b}
}

// Minimal `.Levels` + `.Rooms` hook to exercise `deepen` and `levels_need` end-to-end.
Dummy_Hook :: struct {
	protocol: hook.Protocol(
		{.Levels, .Rooms},
		hook.Levels(dummy_levels_held, dummy_levels_grow),
		hook.Rooms(dummy_rooms_end, dummy_rooms_grow),
		hook.Unused,
	),
	cap_levels: int,
	room_end:   uintptr,
}

dummy_levels_held :: proc "contextless" (raw: rawptr) -> int {
	return (^Dummy_Hook)(raw).cap_levels
}

dummy_levels_grow :: proc "contextless" (raw: rawptr, want: int, s: ^hook.Regs, at: u64) -> bool {
	_ = s
	_ = at
	h := (^Dummy_Hook)(raw)
	h.cap_levels = max(want, h.cap_levels * 2)
	h.room_end += 64
	return true
}

dummy_rooms_end :: proc "contextless" (raw: rawptr) -> uintptr {
	return (^Dummy_Hook)(raw).room_end
}

dummy_rooms_grow :: proc "contextless" (raw: rawptr, s: ^hook.Regs, at: u64) -> bool {
	_ = s
	_ = at
	(^Dummy_Hook)(raw).room_end += 64
	return true
}

Dummy_Walk :: struct {
	stack:     [^]u64,
	depth:     u64,
	limit:     u64,
	room:      u64,
	owned:     bool,
	allocator: runtime.Allocator,
	ctx:       ^runtime.Context,
	hooks:     ^Dummy_Hook,
	rooms:     uintptr,
}

Probe_Data :: struct {
	backing_a:        Mock_Backing,
	backing_b:        Mock_Backing,
	keys:             [KEY_COUNT]string,
	key_bytes:        int,
	results:          [RESULT_COUNT]hook.Walk_Result,
	rules:            tape.Rules,
	piece_src:        [dynamic]u8,
	piece_keys:       [PIECE_DEPTH]tape.Token,
	pieces:           tape.Pieces,
	ok_small_src:     [dynamic]u8,
	ok_small_keys:    [10]tape.Token,
	ok_large_src:     [dynamic]u8,
	ok_large_keys:    [OPEN_KEYS_LARGE]tape.Token,
}

bench_memory_budget_alloc_free :: proc(d: ^Probe_Data) -> u64 {
	d.backing_a.off = 0
	m := hook.Memory_Budget{
		backing = mock_backing_allocator(&d.backing_a),
		limit   = 1024 * 1024,
	}
	a := hook.memory_budget(&m)
	sum: u64
	for i in 0 ..< 256 {
		sz := 32 + (i & 31) * 16
		p, err := runtime.mem_alloc_non_zeroed(sz, 8, a)
		if err == nil {
			sum += u64(len(p))
			p2, err2 := runtime.non_zero_mem_resize(raw_data(p), sz, sz * 2, 8, a)
			if err2 == nil {
				sum += u64(len(p2))
				_ = runtime.mem_free_with_size(raw_data(p2), sz * 2, a)
			}
		}
	}
	return sum + m.held + hook.memory_budget_left(&m)
}

bench_memory_budget_peered :: proc(d: ^Probe_Data) -> u64 {
	d.backing_a.off = 0
	d.backing_b.off = 0
	ba := mock_backing_allocator(&d.backing_a)
	bb := mock_backing_allocator(&d.backing_b)
	opts := tape.Options{budget = {memory = 4096}, scratch = bb}
	rb: hook.Read_Budget
	main_a := hook.read_budget(&rb, opts, ba)
	local: hook.Memory_Budget
	scratch_a := hook.scratch(opts, main_a, &local)

	sum: u64
	for i in 0 ..< 128 {
		sz := 64 + (i & 15) * 32
		p, err := runtime.mem_alloc_non_zeroed(sz, 8, main_a)
		if err != nil {
			if e := hook.memory_budget_error(&rb.main, err); e != nil {
				sum += 1
			}
			continue
		}
		q, serr := runtime.mem_alloc_non_zeroed(sz, 8, scratch_a)
		if serr != nil {
			if e := hook.memory_budget_error(&rb.main, serr); e != nil {
				sum += 2
			}
		} else {
			sum += u64(len(q))
			_ = runtime.mem_free_with_size(raw_data(q), sz, scratch_a)
		}
		sum += u64(len(p))
		_ = runtime.mem_free_with_size(raw_data(p), sz, main_a)
	}
	// Also exercise a 2-hop chained local scratch budget.
	tight_opts := tape.Options{budget = {memory = 1024}, scratch = bb}
	local = {}
	tight_a := hook.scratch(tight_opts, main_a, &local)
	if p, err := runtime.mem_alloc_non_zeroed(256, 8, tight_a); err == nil {
		sum += u64(len(p))
		_ = runtime.mem_free_with_size(raw_data(p), 256, tight_a)
	}
	if _, err := runtime.mem_alloc_non_zeroed(2048, 8, tight_a); err != nil {
		if _, is_exc := hook.memory_budget_error(&local, err).(tape.Exceeded); is_exc {
			sum += 7
		}
	}
	return sum + hook.memory_budget_left(&rb.main)
}

bench_expected_key_batch :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< 16 {
		for k in d.keys {
			ek := hook.expected_key(k)
			sum = sum * 31 + (ek.word ~ ek.head ~ ek.tail)
		}
	}
	return sum
}

bench_walk_error_decode :: proc(d: ^Probe_Data) -> u64 {
	sum: u64
	for _ in 0 ..< 16 {
		for r, i in d.results {
			sr := hook.steps_result(r, u64(i & 3))
			at, err, stopped := hook.walk_error(sr, &d.rules)
			sum += at + u64(stopped)
			#partial switch e in err {
			case tape.Fault:
				sum += u64(e.kind) + u64(e.detail) << 8 + (1 if e.rules != nil else 0)
			case tape.Exceeded:
				sum += u64(e.kind) << 16
			case runtime.Allocator_Error:
				sum += u64(e) << 24
			}
		}
	}
	return sum
}

// Spells an error for parity: a fault's rules pointer differs between processes, so only its format is named.
error_text :: proc(err: tape.Error) -> string {
	if f, is_fault := err.(tape.Fault); is_fault {
		return fmt.tprintf("Fault(at=%d, kind=%v, detail=%d, rules=%s)", f.at, f.kind, f.detail, f.rules.format if f.rules != nil else "nil")
	}
	return fmt.tprint(err)
}

parity_walk_error_decode :: proc(d: ^Probe_Data) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r, i in d.results {
		at, err, stopped := hook.walk_error(hook.steps_result(r, u64(i & 3)), &d.rules)
		fmt.sbprintln(&b, at, stopped, error_text(err))
	}
	return strings.to_string(b)
}

bench_deepen_levels_grow :: proc(d: ^Probe_Data) -> u64 {
	ctx := context
	frame: [4]u64
	sum: u64
	for _ in 0 ..< 32 {
		d.backing_a.off = 0
		h := Dummy_Hook{cap_levels = 4, room_end = 1024}
		w := Dummy_Walk{
			stack     = raw_data(frame[:]),
			depth     = 4,
			limit     = 256,
			room      = len(frame),
			allocator = mock_backing_allocator(&d.backing_a),
			ctx       = &ctx,
			hooks     = &h,
			rooms     = h.room_end,
		}
		regs: hook.Regs
		for w.depth < w.limit {
			if rc := hook.deepen(&w, &regs, 0, w.depth); rc != 0 {
				break
			}
		}
		saved := hook.levels_scope(&w, 2)
		sum += hook.held_depth(&h, &regs, w.room)
		hook.levels_leave(&w, saved)
		sum += w.depth + u64(w.rooms)
		if w.owned {
			hook.levels_free(&w)
		}
	}
	return sum
}

bench_piece_track_and_path :: proc(d: ^Probe_Data) -> u64 {
	s := (^hook.Piece_State)(d.pieces.state)
	ctx := context
	refused := false
	sum: u64
	for _ in 0 ..< 16 {
		clear(&s.opened)
		clear(&s.names)
		clear(&s.steps_buf)
		d.pieces.open = nil
		for i in 0 ..< PIECE_DEPTH {
			kind: tape.Kind = .Object if (i & 1) == 0 else .Array
			ok := hook.piece_track_container(&ctx, s, &refused, tape.Token{kind = kind, role = .Value})
			if !ok {
				break
			}
			if kind == .Object {
				s.opened[len(s.opened) - 1].key = d.piece_keys[i]
			}
		}
		// Cold path build (decodes keys from window) + warm path rebuild (copies cached names).
		if hook.piece_path(&d.pieces, d.piece_src[:], &MOCK_FMT) == nil {
			sum += u64(len(d.pieces.open))
		}
		if hook.piece_path(&d.pieces, d.piece_src[:], &MOCK_FMT) == nil {
			sum += u64(len(d.pieces.open))
		}
		for _ in 0 ..< PIECE_DEPTH {
			_ = hook.piece_track_container(&ctx, s, &refused, tape.Token{kind = .End})
		}
	}
	return sum
}

bench_memory_budget_atomic :: proc(d: ^Probe_Data) -> u64 {
	d.backing_a.off = 0
	la: hook.Locked_Allocator
	hook.locked_allocator_init(&la, mock_backing_allocator(&d.backing_a))
	m := hook.Memory_Budget{
		backing = hook.locked_allocator(&la),
		limit   = 1024 * 1024,
	}
	a := hook.memory_budget(&m)
	sum: u64
	for i in 0 ..< 256 {
		sz := 32 + (i & 31) * 16
		p, err := runtime.mem_alloc_non_zeroed(sz, 8, a)
		if err == nil {
			sum += u64(len(p))
			p2, err2 := runtime.non_zero_mem_resize(raw_data(p), sz, sz * 2, 8, a)
			if err2 == nil {
				sum += u64(len(p2))
				p3, err3 := runtime.non_zero_mem_resize(raw_data(p2), sz * 2, sz, 8, a)
				if err3 == nil {
					sum += u64(len(p3))
					_ = runtime.mem_free_with_size(raw_data(p3), sz, a)
				}
			}
		}
	}
	return sum + m.held + hook.memory_budget_left(&m)
}

bench_open_keys_small :: proc(d: ^Probe_Data) -> u64 {
	ctx := context
	room: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---
	ok: hook.Open_Keys
	sum: u64
	for rep in 0 ..< 64 {
		hook.open_keys_init(&ok, room[:], d.ok_small_src[:], &MOCK_FMT, context.allocator, &ctx)
		// Mix of 1-key, 4-key, 8-key, and 10-key objects (typical JSON objects).
		for count in ([?]int{1, 4, 8, 10}) {
			hook.open_keys_open(&ok)
			for i in 0 ..< count {
				hook.open_keys_key(&ok, d.ok_small_keys[i])
			}
			hook.open_keys_close(&ok)
		}
		if (rep & 7) == 7 {
			hook.open_keys_open(&ok)
			for i in 0 ..< 6 {
				hook.open_keys_key(&ok, d.ok_small_keys[i])
			}
			hook.open_keys_key(&ok, d.ok_small_keys[2])
			hook.open_keys_close(&ok)
		}
		sum = sum * 31 + ok.repeat + u64(ok.n)
		hook.open_keys_destroy(&ok)
	}
	return sum
}

bench_open_keys_large :: proc(d: ^Probe_Data) -> u64 {
	ctx := context
	room: [hook.OPEN_KEYS_INLINE]hook.Open_Key = ---
	ok: hook.Open_Keys
	sum: u64
	for rep in 0 ..< 16 {
		hook.open_keys_init(&ok, room[:], d.ok_large_src[:], &MOCK_FMT, context.allocator, &ctx)
		// 24-key object (inline 128-slot hash table) + 96-key object (heap-spilled room + 256-slot table).
		hook.open_keys_open(&ok)
		for i in 0 ..< 24 {
			hook.open_keys_key(&ok, d.ok_large_keys[i])
		}
		hook.open_keys_close(&ok)
		hook.open_keys_open(&ok)
		for i in 0 ..< OPEN_KEYS_LARGE {
			hook.open_keys_key(&ok, d.ok_large_keys[i])
		}
		if (rep & 3) == 3 {
			hook.open_keys_key(&ok, d.ok_large_keys[17])
		}
		hook.open_keys_close(&ok)
		sum = sum * 31 + ok.repeat + u64(ok.n)
		hook.open_keys_destroy(&ok)
	}
	return sum
}

main :: proc() {
	d := new(Probe_Data)
	defer {
		for i in 0 ..< KEY_COUNT {
			if i != 0 && (i & 7) != 7 {
				delete(d.keys[i])
			}
		}
		tape.destroy(&d.pieces)
		delete(d.piece_src)
		delete(d.ok_small_src)
		delete(d.ok_large_src)
		free(d)
		free_all(context.temp_allocator)
	}

	// 1. 64 keys covering empty, <=8B, 9..16B, 17..48B, and escaped names.
	alphabet := "abcdefghijklmnopqrstuvwxyz0123456789_ABCDEFGHIJK"
	for i in 0 ..< KEY_COUNT {
		if i == 0 {
			d.keys[i] = ""
			continue
		}
		if (i & 7) == 7 {
			d.keys[i] = "escaped\"key\\name" if (i & 8) == 0 else "ctrl\nkey"
			d.key_bytes += len(d.keys[i])
			continue
		}
		klen := 1 + (i * 5) % 40
		buf := make([]u8, klen)
		for j in 0 ..< klen {
			buf[j] = alphabet[(i + j) % len(alphabet)]
		}
		d.keys[i] = string(buf)
		d.key_bytes += klen
	}

	// 2. 256 mixed Walk_Result values across normal, special outcomes, and faults.
	outcomes := [8]u8{
		0,
		hook.WALK_MORE,
		hook.WALK_STOPPED,
		hook.WALK_TOO_DEEP,
		hook.WALK_STEPS,
		hook.WALK_EXPANSION,
		hook.WALK_NO_MEMORY,
		u8(tape.Fault_Kind.Bad_Char),
	}
	for i in 0 ..< RESULT_COUNT {
		d.results[i] = hook.walk_result(u64(i * 17), outcomes[i & 7], u8(i & 3))
	}

	// 3. Piece_State and key tokens for `piece_track_and_path`.
	d.pieces.allocator = context.allocator
	s, serr := hook.piece_state(&d.pieces, hook.Piece_State)
	if serr != nil {
		return
	}
	s.opened.allocator = d.pieces.allocator
	s.names.allocator = d.pieces.allocator
	s.steps_buf.allocator = d.pieces.allocator
	name_buf: [32]u8
	for i in 0 ..< PIECE_DEPTH {
		lo := u64(len(d.piece_src))
		name := fmt.bprintf(name_buf[:], "level_%02d_member", i)
		append(&d.piece_src, name)
		d.piece_keys[i] = tape.Token{lo = lo, n = u32(len(name)), kind = .String, role = .Key}
	}

	// 4. Key fixtures for `open_keys_small` and `open_keys_large`.
	small_names := [10]string{"id", "type", "name", "status", "created", "updated_at", "count", "active", "payload_len", "tag"}
	for name, i in small_names {
		lo := u64(len(d.ok_small_src))
		append(&d.ok_small_src, name)
		d.ok_small_keys[i] = tape.Token{lo = lo, n = u32(len(name)), kind = .String, role = .Key}
	}
	for i in 0 ..< OPEN_KEYS_LARGE {
		lo := u64(len(d.ok_large_src))
		name := fmt.bprintf(name_buf[:], "field_%03d_val", i)
		append(&d.ok_large_src, name)
		d.ok_large_keys[i] = tape.Token{lo = lo, n = u32(len(name)), kind = .String, role = .Key}
	}

	bench.run_with("memory_budget_alloc_free", 0, d, bench_memory_budget_alloc_free)
	bench.run_with("memory_budget_atomic", 0, d, bench_memory_budget_atomic)
	bench.run_with("memory_budget_peered", 0, d, bench_memory_budget_peered)
	bench.run_with("expected_key_batch", d.key_bytes * 16, d, bench_expected_key_batch)
	bench.run_with("walk_error_decode", 0, d, bench_walk_error_decode, parity_walk_error_decode)
	bench.run_with("deepen_levels_grow", 0, d, bench_deepen_levels_grow)
	bench.run_with("piece_track_and_path", len(d.piece_src) * 32, d, bench_piece_track_and_path)
	bench.run_with("open_keys_small", len(d.ok_small_src) * 64, d, bench_open_keys_small)
	bench.run_with("open_keys_large", len(d.ok_large_src) * 16, d, bench_open_keys_large)
}
