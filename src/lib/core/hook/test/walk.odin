package hook_test

import "base:runtime"
import "core:testing"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

// `Open_Level.name` is widened to `int` so open-path offsets never wrap negative at 2 GiB.
#assert(type_of(hook.Open_Level{}.name) == int)

@(private = "file")
Dummy_Walk :: struct {
	stack:     [^]u64,
	depth:     u64,
	limit:     u64,
	room:      u64,
	owned:     bool,
	allocator: runtime.Allocator,
	ctx:       ^runtime.Context,
	hooks:     ^hook.No_Hooks,
	rooms:     uintptr,
}

// `levels_room` rejects `want` whose byte size would overflow `int`, and `deepen` rejects `want` whose sum with `held`
// would overflow `int`, both without allocating or wrapping.
@(test)
levels_guards_int_overflow :: proc(t: ^testing.T) {
	testkit.deadline(t)
	ctx := context
	frame: [4]u64
	h: hook.No_Hooks
	w := Dummy_Walk{
		stack     = raw_data(frame[:]),
		depth     = 4,
		limit     = max(u64),
		room      = len(frame),
		allocator = context.allocator,
		ctx       = &ctx,
		hooks     = &h,
	}

	// `levels_room` rejects `want > max(int) / size_of(u64)`.
	too_many := u64(max(int) / size_of(u64)) + 1
	testing.expect(t, !hook.levels_room(&w, too_many))
	testing.expect(t, !w.owned && w.room == len(frame))

	// `deepen` rejects `want > max(int) - held` before `held + int(want)` can wrap.
	regs: hook.Regs
	testing.expect_value(t, hook.deepen(&w, &regs, max(int) - 1, 0), hook.WALK_NO_MEMORY)
	testing.expect_value(t, w.depth, u64(4))
	testing.expect(t, !w.owned)
}

// When `piece_path` fails with OOM after an earlier window populated `p.open`, `p.open` is cleared to nil instead of
// dangling into freed `names` or resized `steps_buf`.
@(test)
piece_path_clears_open_on_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("alpha beta gamma")
	fmt := tape.Format{}

	p: tape.Pieces
	p.allocator = context.allocator
	defer tape.destroy(&p)

	s, serr := hook.piece_state(&p, hook.Piece_State)
	testing.expect_value(t, serr, nil)
	s.opened.allocator = p.allocator
	s.names.allocator = p.allocator
	s.steps_buf.allocator = p.allocator

	// Window 1: build a 1-step open path ("alpha"), populating `p.open` and `s.steps_buf`.
	_, aerr := append(&s.opened, hook.Open_Level{
		key    = {lo = 0, n = 5, kind = .String, role = .Key},
		count  = 1,
		name   = -1,
		object = true,
	})
	testing.expect_value(t, aerr, nil)
	testing.expect_value(t, hook.piece_path(&p, src, &fmt), nil)
	testing.expect_value(t, len(p.open), 1)
	testing.expect_value(t, p.open[0], tape.Step(tape.Name("alpha")))

	// Window 2: grow `s.opened` past `cap(s.steps_buf)` and fail specifically when `s.steps_buf` tries to grow inside
	// loop 2 (after `names` and `places` succeed and after `s.steps_buf` was cleared and partially written).
	need := cap(s.steps_buf) + 2
	for len(s.opened) < need {
		_, e := append(&s.opened, hook.Open_Level{
			key    = {lo = 6, n = 4, kind = .String, role = .Key},
			count  = 1,
			name   = -1,
			object = true,
		})
		testing.expect_value(t, e, nil)
	}

	// Route `s.steps_buf` through an allocator that immediately refuses growth so loop 2 writes into existing slots
	// and then OOMs on the growth append while `names` is freed by `defer`.
	fa := testkit.Failing{backing = context.allocator, fail_at = 0, sticky = true}
	s.steps_buf.allocator = testkit.failing_allocator(&fa)
	defer s.steps_buf.allocator = p.allocator

	err := hook.piece_path(&p, src, &fmt)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, p.open == nil)
}

// `expected_key` packs short (<= 8 B) and long (> 8 B) unescaped names into `(word, head, tail)` and returns
// `NO_EXPECTED_KEY` for names requiring JSON string escapes (`"`, `\`, or control bytes < 0x20).
@(test)
expected_key_encoding_and_escapes :: proc(t: ^testing.T) {
	testkit.deadline(t)

	empty := hook.expected_key("")
	testing.expect_value(t, empty.word, tape.key_word(0))
	testing.expect_value(t, empty.head, u64(0))
	testing.expect_value(t, empty.tail, u64(0))

	short := hook.expected_key("id")
	testing.expect_value(t, short.word, tape.key_word(2))
	testing.expect_value(t, short.head, u64('i') | u64('d') << 8)
	testing.expect_value(t, short.tail, u64(0xFFFF))

	eight := hook.expected_key("abcdefgh")
	testing.expect_value(t, eight.word, tape.key_word(8))
	testing.expect_value(t, eight.tail, ~u64(0))

	twelve := hook.expected_key("abcdefghijkl")
	testing.expect_value(t, twelve.word, tape.key_word(12))
	testing.expect_value(t, twelve.head, eight.head)
	testing.expect_value(t, twelve.tail, hook.expected_key("efghijkl").head)

	testing.expect_value(t, hook.expected_key("a\"b").word, hook.NO_EXPECTED_KEY)
	testing.expect_value(t, hook.expected_key("a\\b").word, hook.NO_EXPECTED_KEY)
	testing.expect_value(t, hook.expected_key("a\nb").word, hook.NO_EXPECTED_KEY)
	testing.expect_value(t, hook.expected_key("a\x00b").word, hook.NO_EXPECTED_KEY)
}

// Exhaustive oracle test verifying SWAR `expected_key` matches byte-by-byte packing across lengths 0..40 and all
// 256 byte values at every position.
@(test)
expected_key_matches_oracle :: proc(t: ^testing.T) {
	testkit.deadline(t)
	oracle :: proc(name: string) -> hook.Expected_Key {
		n := len(name)
		for c in transmute([]u8)name {
			if c == '"' || c == '\\' || c < 0x20 {
				return {word = hook.NO_EXPECTED_KEY}
			}
		}
		k := hook.Expected_Key{word = tape.key_word(u64(n))}
		for i in 0 ..< min(n, 8) {
			k.head |= u64(name[i]) << (8 * uint(i))
		}
		if n <= 8 {
			k.tail = ~u64(0) >> (64 - 8 * uint(n)) if n > 0 else 0
			return k
		}
		for i in 0 ..< 8 {
			k.tail |= u64(name[n - 8 + i]) << (8 * uint(i))
		}
		return k
	}

	buf: [40]u8
	for n in 0 ..= len(buf) {
		for i in 0 ..< n {
			buf[i] = u8('a' + (i % 26))
		}
		s := string(buf[:n])
		testing.expect_value(t, hook.expected_key(s), oracle(s))
		for pos in 0 ..< n {
			saved := buf[pos]
			for b in 0 ..< 256 {
				buf[pos] = u8(b)
				testing.expect_value(t, hook.expected_key(s), oracle(s))
			}
			buf[pos] = saved
		}
	}
}

@(private = "file")
Levels_Hook :: struct {
	protocol: hook.Protocol({.Levels}, hook.Levels(levels_hook_held, levels_hook_grow), hook.Unused, hook.Unused),
	held:     int,
}

@(private = "file")
levels_hook_held :: proc "contextless" (h: rawptr) -> int {
	return (^Levels_Hook)(h).held
}

@(private = "file")
levels_hook_grow :: proc "contextless" (h: rawptr, want: int, s: ^hook.Regs, at: u64) -> bool {
	_ = h
	_ = want
	_ = s
	_ = at
	return false
}

// `held_depth` saturates at 0 instead of underflowing when `levels_held(h) < regs.c`, and `deepen` handles
// `w.depth >= 1 << 63` without wrapping `2 * w.depth + 1`.
@(test)
levels_saturates_underflow_and_high_depth :: proc(t: ^testing.T) {
	testkit.deadline(t)
	lh := Levels_Hook{held = 2}
	regs := hook.Regs{c = 5}
	testing.expect_value(t, hook.held_depth(&lh, &regs, 16), u64(0))
	lh.held = -3
	testing.expect_value(t, hook.held_depth(&lh, &regs, 16), u64(0))
	lh.held = 9
	testing.expect_value(t, hook.held_depth(&lh, &regs, 16), u64(4))

	ctx := context
	frame: [4]u64
	nh: hook.No_Hooks
	w := Dummy_Walk{
		stack     = raw_data(frame[:]),
		depth     = (u64(1) << 63) + 10,
		limit     = (u64(1) << 63) + 20,
		room      = len(frame),
		allocator = context.allocator,
		ctx       = &ctx,
		hooks     = &nh,
	}
	// Overflow-free `want` equals `w.limit` (> max(int)), rejected cleanly as `WALK_NO_MEMORY` without wrapping.
	testing.expect_value(t, hook.deepen(&w, &regs, 0, 0), hook.WALK_NO_MEMORY)
	testing.expect_value(t, w.depth, (u64(1) << 63) + 10)
}

// `piece_path` handles empty stacks, warm in-place cache reuse, zero-count array elements without underflow,
// and uninitialized `s.steps_buf.allocator`.
@(test)
piece_path_reuse_and_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := transmute([]u8)string("alpha beta")
	fmt := tape.Format{}

	p: tape.Pieces
	p.allocator = context.allocator
	defer tape.destroy(&p)

	s, serr := hook.piece_state(&p, hook.Piece_State)
	testing.expect_value(t, serr, nil)
	s.opened.allocator = p.allocator
	s.names.allocator = p.allocator
	// Intentionally leave `s.steps_buf.allocator` nil so `piece_path` initializes it to `piece_lists(p)`.

	// Empty path succeeds with nil `p.open`.
	testing.expect_value(t, hook.piece_path(&p, src, &fmt), nil)
	testing.expect(t, p.open == nil)

	// Open object + zero-count outer array + inner object (tests `lv.count == 0` guard + warm reuse + in-place append).
	_, aerr := append(&s.opened, hook.Open_Level{key = {lo = 0, n = 5, kind = .String, role = .Key}, name = -1, object = true})
	testing.expect_value(t, aerr, nil)
	_, aerr = append(&s.opened, hook.Open_Level{key = {kind = .End}, count = 0, name = -1, object = false})
	testing.expect_value(t, aerr, nil)
	_, aerr = append(&s.opened, hook.Open_Level{key = {lo = 6, n = 4, kind = .String, role = .Key}, name = -1, object = true})
	testing.expect_value(t, aerr, nil)

	// Window 1: cold decode.
	testing.expect_value(t, hook.piece_path(&p, src, &fmt), nil)
	testing.expect_value(t, len(p.open), 3)
	testing.expect_value(t, p.open[0], tape.Step(tape.Name("alpha")))
	testing.expect_value(t, p.open[1], tape.Step(tape.Index(0)))
	testing.expect_value(t, p.open[2], tape.Step(tape.Name("beta")))

	// Window 2: warm all-cached fast path (src no longer needed).
	testing.expect_value(t, hook.piece_path(&p, nil, &fmt), nil)
	testing.expect_value(t, len(p.open), 3)
	testing.expect_value(t, p.open[0], tape.Step(tape.Name("alpha")))
	testing.expect_value(t, p.open[2], tape.Step(tape.Name("beta")))

	// Window 3: pop inner key, append a new uncached key (in-place prefix reuse).
	pop(&s.opened)
	_, aerr = append(&s.opened, hook.Open_Level{key = {lo = 6, n = 4, kind = .String, role = .Key}, name = -1, object = true})
	testing.expect_value(t, aerr, nil)
	testing.expect_value(t, hook.piece_path(&p, src, &fmt), nil)
	testing.expect_value(t, len(p.open), 3)
	testing.expect_value(t, p.open[0], tape.Step(tape.Name("alpha")))
	testing.expect_value(t, p.open[2], tape.Step(tape.Name("beta")))
}

@(private = "file")
Credits_Hook :: struct {
	credit:   u8,
	protocol: hook.Protocol({.Credits}, hook.Unused, hook.Unused, hook.Unused),
}

// `hook.check` validates the `.Credits` protocol capability and its `credit: u8` field.
@(test)
credits_protocol_check :: proc(t: ^testing.T) {
	testkit.deadline(t)
	hook.check(Credits_Hook)
	h: Credits_Hook
	testing.expect_value(t, h.credit, u8(0))
}
