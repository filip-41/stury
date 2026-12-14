package hook_test

import "base:runtime"
import "core:mem"
import "core:testing"
import "stury:lib/core/hook"
import testkit "stury:testkit/util"

@(test)
grow_and_free_stack_lifecycle :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Inline-only free_stack is a safe no-op even with nil allocator.
	buf := [4]u64{10, 20, 30, 40}
	s := raw_data(buf[:])
	held := len(buf)
	hook.free_stack(s, held, len(buf), mem.nil_allocator())

	// Track exact live bytes via Memory_Budget across inline->heap and heap->heap growths.
	m := hook.Memory_Budget{backing = context.allocator, limit = 1024}
	a := hook.memory_budget(&m)

	// 1. Inline -> heap (4 -> 8 items).
	err := hook.grow_stack(&s, &held, len(buf), a)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, held, 8)
	testing.expect(t, s != raw_data(buf[:]))
	testing.expect_value(t, m.held, u64(8 * size_of(u64)))
	for i in 0 ..< 4 {
		testing.expect_value(t, s[i], u64((i + 1) * 10))
		s[4 + i] = u64((i + 5) * 10)
	}

	// 2. Double growth (8 -> 16 items via non_zero_mem_resize).
	err = hook.grow_stack(&s, &held, len(buf), a)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, held, 16)
	testing.expect_value(t, m.held, u64(16 * size_of(u64)))
	for i in 0 ..< 8 {
		testing.expect_value(t, s[i], u64((i + 1) * 10))
	}

	// 3. Free returns all tracked bytes.
	hook.free_stack(s, held, len(buf), a)
	testing.expect_value(t, m.held, u64(0))
}

@(test)
grow_stack_oom_nil_short_and_no_resize :: proc(t: ^testing.T) {
	testkit.deadline(t)

	buf := [4]u32{1, 2, 3, 4}

	// Nil allocator and zero allocator return .Out_Of_Memory without mutating stack/held.
	s := raw_data(buf[:])
	held := len(buf)
	testing.expect_value(t, hook.grow_stack(&s, &held, len(buf), mem.nil_allocator()), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, s == raw_data(buf[:]) && held == 4)
	testing.expect_value(t, hook.grow_stack(&s, &held, len(buf), runtime.Allocator{}), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, s == raw_data(buf[:]) && held == 4)

	// Invalid held (<= 0 or overflow) returns .Out_Of_Memory cleanly.
	zero_held := 0
	testing.expect_value(t, hook.grow_stack(&s, &zero_held, len(buf), context.allocator), runtime.Allocator_Error.Out_Of_Memory)
	huge_held := max(int) / size_of(u32)
	testing.expect_value(t, hook.grow_stack(&s, &huge_held, len(buf), context.allocator), runtime.Allocator_Error.Out_Of_Memory)

	// OOM on inline->heap and on heap->heap leaves prior allocation intact and cleanly freeable.
	m := hook.Memory_Budget{backing = context.allocator, limit = u64(8 * size_of(u32))}
	a := hook.memory_budget(&m)
	testing.expect_value(t, hook.grow_stack(&s, &held, len(buf), a), nil)
	testing.expect_value(t, held, 8)
	prev := s
	testing.expect_value(t, hook.grow_stack(&s, &held, len(buf), a), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, s == prev && held == 8 && s[3] == 4)
	hook.free_stack(s, held, len(buf), a)
	testing.expect_value(t, m.held, u64(0))

	// Short-returning allocator frees the short slice and reports .Out_Of_Memory.
	ss := testkit.Short_Resize_Alloc{backing = context.allocator, mode = .One_Short, sticky = true}
	short_alloc := testkit.short_resize_allocator(&ss)
	s = raw_data(buf[:])
	held = len(buf)
	testing.expect_value(t, hook.grow_stack(&s, &held, len(buf), short_alloc), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, s == raw_data(buf[:]) && held == 4)

	// Allocator without Resize_Non_Zeroed falls back cleanly to alloc + copy + free.
	nr := testkit.Sized_Alloc{backing = context.allocator, no_resize = true}
	no_resize_alloc := testkit.sized_allocator(&nr)
	s = raw_data(buf[:])
	held = len(buf)
	testing.expect_value(t, hook.grow_stack(&s, &held, len(buf), no_resize_alloc), nil)
	testing.expect_value(t, held, 8)
	s[7] = 99
	testing.expect_value(t, hook.grow_stack(&s, &held, len(buf), no_resize_alloc), nil)
	testing.expect_value(t, held, 16)
	testing.expect(t, s[0] == 1 && s[3] == 4 && s[7] == 99)
	hook.free_stack(s, held, len(buf), no_resize_alloc)

	// Zero-sized element type compiles cleanly and returns `.Out_Of_Memory`.
	Empty :: struct {}
	zbuf: [4]Empty
	zs := raw_data(zbuf[:])
	zheld := len(zbuf)
	testing.expect_value(t, hook.grow_stack(&zs, &zheld, len(zbuf), context.allocator), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, zheld, 4)
}
