package hook_test

import "base:runtime"
import "core:testing"
import "stury:lib/base/kernel"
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

	// `levels_room` frees short slices without committing `w.room`, and falls back to alloc+copy+free on `.Mode_Not_Implemented`.
	sr := testkit.Short_Resize_Alloc{backing = context.allocator, mode = .One_Short, sticky = true}
	w.allocator = testkit.short_resize_allocator(&sr)
	testing.expect(t, !hook.levels_room(&w, 8) && w.stack == raw_data(frame[:]) && !w.owned && w.room == len(frame))
	sa := testkit.Sized_Alloc{backing = context.allocator, no_resize = true}
	frame[0] = 0xCAFE
	w.allocator = testkit.sized_allocator(&sa)
	testing.expect(t, hook.levels_room(&w, 8) && hook.levels_room(&w, 16) && w.stack[0] == 0xCAFE)
	hook.levels_free(&w)
	testing.expect_value(t, sa.held, 0)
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
		if !kernel.utf8_valid(transmute([]u8)name) {
			return {word = hook.NO_EXPECTED_KEY}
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
