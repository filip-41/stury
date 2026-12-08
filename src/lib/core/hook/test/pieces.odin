package hook_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

// `piece_track_scalar` safely handles `n == 0` (including `.Key`), ignores metadata roles (`> .Key`),
// records `.Key` tokens with `name = -1`, and increments `count` / clears `key.kind` on scalar `.Value` tokens.
@(test)
piece_track_scalar_edges_and_roles :: proc(t: ^testing.T) {
	testkit.deadline(t)
	s: hook.Piece_State
	s.opened.allocator = context.allocator
	defer delete(s.opened)

	// Empty `s.opened` (`n == 0`): `.Key`, `.Value`, and metadata roles must not write OOB.
	testing.expect(t, hook.piece_track_scalar(&s, {lo = 0, n = 3, kind = .String, role = .Key}))
	testing.expect(t, hook.piece_track_scalar(&s, {lo = 4, n = 1, kind = .Number, role = .Value}))
	testing.expect(t, hook.piece_track_scalar(&s, {lo = 5, n = 2, kind = .Number, role = .Tag}))
	testing.expect_value(t, len(s.opened), 0)

	// Push an open object with a pre-cached key (`name = 7`) and verify `.Key` resets `name` to -1.
	_, err := append(&s.opened, hook.Open_Level{key = {kind = .End}, name = 7, name_n = 3, object = true})
	testing.expect_value(t, err, nil)

	k := tape.Token{lo = 10, n = 4, kind = .String, role = .Key}
	testing.expect(t, hook.piece_track_scalar(&s, k))
	testing.expect_value(t, s.opened[0].key, k)
	testing.expect_value(t, s.opened[0].name, -1)
	testing.expect_value(t, s.opened[0].count, u64(0))

	// Metadata roles (`> .Key`) between a key and its value must not increment `count` or clear `key`.
	for role in ([?]tape.Role{.Comment, .Comment_Inline, .Tag, .Anchor, .Attribute}) {
		testing.expect(t, hook.piece_track_scalar(&s, {lo = 14, n = 2, kind = .Plain, role = role}))
		testing.expect_value(t, s.opened[0].key, k)
		testing.expect_value(t, s.opened[0].count, u64(0))
	}

	// Scalar `.Value` across every scalar `Kind` increments `count` and clears `key.kind` to `.End`.
	for kind, i in ([?]tape.Kind{.Null, .False, .True, .Number, .Bytes, .String, .Plain}) {
		testing.expect(t, hook.piece_track_scalar(&s, k))
		testing.expect(t, hook.piece_track_scalar(&s, {lo = u64(20 + i), n = 1, kind = kind, role = .Value}))
		testing.expect_value(t, s.opened[0].count, u64(i + 1))
		testing.expect_value(t, s.opened[0].key.kind, tape.Kind.End)
	}
}

// `piece_track_container` pushes/pops containers, updates parent counts and clears parent keys on `.End`,
// safely ignores `.End` on an empty stack, and sets `refused^` on OOM during growth.
@(test)
piece_track_container_and_nest_of :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ctx := context
	refused := false
	s: hook.Piece_State
	s.opened.allocator = context.allocator
	defer delete(s.opened)

	// `.End` on empty stack is a safe no-op.
	testing.expect(t, hook.piece_track_container(&ctx, &s, &refused, {kind = .End}))
	testing.expect(t, !refused && len(s.opened) == 0)

	// Open root object, set a key, then open nested array value (preserves parent key, increments parent count).
	testing.expect(t, hook.piece_track_container(&ctx, &s, &refused, {kind = .Object, role = .Value}))
	testing.expect_value(t, len(s.opened), 1)
	testing.expect(t, s.opened[0].object && s.opened[0].key.kind == .End && s.opened[0].name == -1)

	k := tape.Token{lo = 1, n = 3, kind = .String, role = .Key}
	testing.expect(t, hook.piece_track_scalar(&s, k))
	testing.expect(t, hook.piece_track_container(&ctx, &s, &refused, {kind = .Array, role = .Value}))
	testing.expect_value(t, len(s.opened), 2)
	testing.expect_value(t, s.opened[0].count, u64(1))
	testing.expect_value(t, s.opened[0].key, k)
	testing.expect(t, !s.opened[1].object)

	// Push deeper containers past initial capacity so both in-cap and `piece_open_grow` paths run.
	for _ in 0 ..< 20 {
		testing.expect(t, hook.piece_track_container(&ctx, &s, &refused, {kind = .Array, role = .Value}))
	}
	testing.expect_value(t, len(s.opened), 22)
	for _ in 0 ..< 20 {
		testing.expect(t, hook.piece_track_container(&ctx, &s, &refused, {kind = .End}))
	}
	// Closing the nested array clears the root object's active key.
	testing.expect(t, hook.piece_track_container(&ctx, &s, &refused, {kind = .End}))
	testing.expect_value(t, len(s.opened), 1)
	testing.expect_value(t, s.opened[0].key.kind, tape.Kind.End)
	testing.expect(t, hook.piece_track_container(&ctx, &s, &refused, {kind = .End}))
	testing.expect_value(t, len(s.opened), 0)

	// OOM in `piece_open_grow` sets `refused^` and returns false without mutating `s.opened`.
	oom_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
		return nil, .Out_Of_Memory
	}
	s_oom: hook.Piece_State
	s_oom.opened.allocator = runtime.Allocator{oom_proc, nil}
	defer delete(s_oom.opened)
	testing.expect(t, !hook.piece_track_container(&ctx, &s_oom, &refused, {kind = .Object, role = .Value}))
	testing.expect(t, refused && len(s_oom.opened) == 0)

	// `nest_of` covers every `Action` variant.
	testing.expect_value(t, hook.nest_of(.Next), hook.Nest.None)
	testing.expect_value(t, hook.nest_of(.Skip), hook.Nest.Skip)
	testing.expect_value(t, hook.nest_of(.Rest), hook.Nest.Rest)
	testing.expect_value(t, hook.nest_of(.Keep), hook.Nest.Keep)
	testing.expect_value(t, hook.nest_of(.Keep_Stubs), hook.Nest.Keep_Stubs)
	testing.expect_value(t, hook.nest_of(.Stop), hook.Nest.None)
	testing.expect_value(t, hook.nest_of(.Grow), hook.Nest.None)
}

// `piece_begin` returns `Exceeded{.Memory}` on `p.from + len(src) > max(int)` without panicking in `piece_src`,
// returns `Piece_Gap` on bad window bounds, and installs custom `release` callbacks cleanly.
@(test)
piece_begin_window_overflow_and_gap :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Overflow guard: `p.from = max(int)` with non-empty `src` must return `Exceeded{.Memory}`, not panic.
	p_ov := tape.Pieces{from = u64(max(int)), keep = u64(max(int)), allocator = context.allocator}
	defer tape.destroy(&p_ov)
	s_ov, text_ov, to_ov, err_ov := hook.piece_begin(&p_ov, hook.Piece_State, nil, []u8{1, 2, 3, 4})
	testing.expect(t, s_ov == nil && text_ov == nil && to_ov == 0)
	testing.expect_value(t, err_ov, tape.Error(tape.Exceeded{at = u64(max(int)), kind = .Memory}))

	// Window gap: `p.from > p.keep` returns `Piece_Gap`.
	p_gap := tape.Pieces{from = 10, keep = 4, at = 8, allocator = context.allocator}
	defer tape.destroy(&p_gap)
	_, _, _, err_gap := hook.piece_begin(&p_gap, hook.Piece_State, nil, []u8{1, 2})
	testing.expect_value(t, err_gap, tape.Error(tape.Piece_Gap{keep = 4, at = 8, from = 10, to = 12}))

	// Valid window with non-zero `from` returns offset-aligned `text` and custom `release` runs on destroy.
	Custom_State :: struct {
		using base: hook.Piece_State,
		freed:      ^bool,
	}
	custom_release :: proc(p: ^tape.Pieces) {
		cs := (^Custom_State)(p.state)
		if cs.freed != nil {
			cs.freed^ = true
		}
		hook.piece_release(p)
	}
	was_freed := false
	{
		p := tape.Pieces{from = 4, keep = 4, at = 6, allocator = context.allocator}
		defer tape.destroy(&p)
		win := []u8{'a', 'b', 'c', 'd'}
		cs, text, to, err := hook.piece_begin(&p, Custom_State, custom_release, win)
		testing.expect_value(t, err, nil)
		testing.expect(t, cs != nil)
		testing.expect_value(t, to, u64(8))
		testing.expect_value(t, string(text[4:8]), "abcd")
		cs.freed = &was_freed
	}
	testing.expect(t, was_freed)
}

// `piece_state` and `piece_path` (`n_opened > 64` heap `places`) return `.Out_Of_Memory` under `mem.nil_allocator()`
// instead of dereferencing nil or writing out of bounds.
@(test)
piece_state_and_path_nil_allocator :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// `piece_state` under `mem.nil_allocator()` returns `(nil, .Out_Of_Memory)`.
	p_nil := tape.Pieces{allocator = mem.nil_allocator()}
	s_nil, serr := hook.piece_state(&p_nil, hook.Piece_State)
	testing.expect(t, s_nil == nil && p_nil.state == nil)
	testing.expect_value(t, serr, runtime.Allocator_Error.Out_Of_Memory)

	// `piece_path` with `n_opened > 64` under `mem.nil_allocator()` returns `.Out_Of_Memory` instead of crashing.
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	s, ok_err := hook.piece_state(&p, hook.Piece_State)
	testing.expect_value(t, ok_err, nil)
	s.opened.allocator = context.allocator
	for _ in 0 ..< 70 {
		_, aerr := append(&s.opened, hook.Open_Level{
			key    = {lo = 0, n = 1, kind = .String, role = .Key},
			name   = -1,
			object = true,
		})
		testing.expect_value(t, aerr, nil)
	}
	src := transmute([]u8)string("k")
	fmt := tape.Format{}

	saved_alloc := p.allocator
	p.allocator = mem.nil_allocator()
	testing.expect_value(t, hook.piece_path(&p, src, &fmt), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, p.open == nil)

	// Restoring a real allocator succeeds across the `n_opened > 64` heap-`places` path.
	p.allocator = saved_alloc
	s.steps_buf.allocator = saved_alloc
	testing.expect_value(t, hook.piece_path(&p, src, &fmt), nil)
	testing.expect_value(t, len(p.open), 70)
	if len(p.open) == 70 {
		testing.expect_value(t, p.open[69], tape.Step(tape.Name("k")))
	}
}

// `piece_lists` and `piece_blocks` return backing allocators directly when `memory == 0`, and share one persistent
// `Budget.memory` cap across windows once initialized with `memory != 0`.
@(test)
piece_lists_and_blocks_shared_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	s, serr := hook.piece_state(&p, hook.Piece_State)
	testing.expect_value(t, serr, nil)

	// Without a memory cap, both return their raw backing allocators.
	testing.expect(t, hook.piece_lists(&p) == p.allocator)
	testing.expect(t, hook.piece_blocks(&p, 0, context.allocator) == context.allocator)

	// With `memory == 128`, `lists` and `blocks` share one 128-byte cap across windows.
	blocks_a := hook.piece_blocks(&p, 128, context.allocator)
	lists_a := hook.piece_lists(&p)
	testing.expect_value(t, s.lists.limit, u64(128))
	testing.expect_value(t, s.blocks.limit, u64(128))

	b1, e1 := runtime.mem_alloc(80, 8, lists_a)
	testing.expect_value(t, e1, nil)
	defer runtime.mem_free_with_size(raw_data(b1), 80, lists_a)

	_, e2 := runtime.mem_alloc(49, 8, blocks_a)
	testing.expect_value(t, e2, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, hook.memory_budget_error(&s.blocks, e2), tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}))

	// Re-calling `piece_blocks` on a later window keeps the existing cap and updates `s.blocks.backing`.
	arena: mem.Arena
	buf: [128]u8
	mem.arena_init(&arena, buf[:])
	blocks_a2 := hook.piece_blocks(&p, 128, mem.arena_allocator(&arena))
	b2, e3 := runtime.mem_alloc(48, 8, blocks_a2)
	testing.expect_value(t, e3, nil)
	testing.expect_value(t, len(b2), 48)
	testing.expect_value(t, s.lists.held + s.blocks.held, u64(128))
}

// `piece_path` handles empty plain keys, normal plain keys, and `SPELLING_DECODE` keys through `piece_decode_key`.
@(test)
piece_path_plain_empty_and_decoded_keys :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dec_room :: proc "contextless" (src: []u8, tok: tape.Node, _: ^tape.Format_Ext) -> int {
		_ = src
		return int(tok.n)
	}
	dec_fn :: proc "contextless" (src: []u8, tok: tape.Node, buf: []u8, _: ^tape.Format_Ext) -> (string, bool) {
		raw := src[tok.lo:][:tok.n]
		out := 0
		for i := 0; i < len(raw) && out < len(buf); i += 1 {
			if raw[i] == '\\' && i + 1 < len(raw) {
				i += 1
			}
			buf[out] = raw[i]
			out += 1
		}
		return string(buf[:out]), true
	}
	fmt := tape.Format{name = "esc", room = dec_room, decode = dec_fn}
	src := transmute([]u8)string(`plaina\b`)

	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	s, serr := hook.piece_state(&p, hook.Piece_State)
	testing.expect_value(t, serr, nil)
	s.opened.allocator = p.allocator

	_, _ = append(&s.opened, hook.Open_Level{key = {lo = 0, n = 0, kind = .String, role = .Key}, name = -1, object = true})
	_, _ = append(&s.opened, hook.Open_Level{key = {lo = 0, n = 5, kind = .String, role = .Key}, name = -1, object = true})
	_, _ = append(&s.opened, hook.Open_Level{key = {lo = 5, n = 3, kind = .String, role = .Key, spelling = tape.SPELLING_DECODE}, name = -1, object = true})

	testing.expect_value(t, hook.piece_path(&p, src, &fmt), nil)
	if testing.expect_value(t, len(p.open), 3) {
		testing.expect_value(t, p.open[0], tape.Step(tape.Name("")))
		testing.expect_value(t, p.open[1], tape.Step(tape.Name("plain")))
		testing.expect_value(t, p.open[2], tape.Step(tape.Name("ab")))
	}
	// Second call hits warm cached path without reading `src`.
	testing.expect_value(t, hook.piece_path(&p, nil, &fmt), nil)
	if testing.expect_value(t, len(p.open), 3) {
		testing.expect_value(t, p.open[0], tape.Step(tape.Name("")))
		testing.expect_value(t, p.open[1], tape.Step(tape.Name("plain")))
		testing.expect_value(t, p.open[2], tape.Step(tape.Name("ab")))
	}
}
