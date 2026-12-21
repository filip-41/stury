package hook_test

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:testing"
import "core:thread"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import testkit "stury:testkit/util"

// A memory budget counts each block it allocates, a resize by its change and a free by its size, and refuses a block
// that takes it one byte past the limit.
@(test)
memory_budget_counts_what_it_holds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	m := hook.Memory_Budget {
		backing = context.allocator,
		limit   = 100,
	}
	a := hook.memory_budget(&m)
	first, err := runtime.mem_alloc(60, 8, a)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, 60)
	_, err = runtime.mem_alloc(41, 8, a)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, m.refused)
	testing.expect_value(t, m.held, 60)
	m.refused = false
	second, serr := runtime.mem_alloc(40, 8, a)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, m.held, 100)
	testing.expect(t, !m.refused)
	// A shrink gives bytes back, and a growth is counted by its change.
	second, serr = runtime.mem_resize(raw_data(second), 40, 10, 8, a)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, m.held, 70)
	_, err = runtime.mem_resize(raw_data(second), 10, 41, 8, a)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, m.held, 70)
	second, serr = runtime.mem_resize(raw_data(second), 10, 40, 8, a)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, m.held, 100)
	// A free gives its block back.
	testing.expect_value(t, runtime.mem_free_with_size(raw_data(second), 40, a), nil)
	testing.expect_value(t, m.held, 60)
	third, terr := runtime.mem_alloc(40, 8, a)
	testing.expect_value(t, terr, nil)
	testing.expect_value(t, m.held, 100)
	testing.expect_value(t, runtime.mem_free_with_size(raw_data(third), 40, a), nil)
	testing.expect_value(t, runtime.mem_free_with_size(raw_data(first), 60, a), nil)
	testing.expect_value(t, m.held, 0)
}

// A backing `.Out_Of_Memory` on an unrefused budget stays `.Out_Of_Memory`; a latched refusal (`m.refused`) names only
// `.Out_Of_Memory` (never nil, faults, or other errors) and survives `.Mode_Not_Implemented` and backing OOMs.
@(test)
memory_budget_refusal_latching_and_error_mapping :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Arena
	buf: [64]u8
	mem.arena_init(&arena, buf[:])
	exceeded := tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory})
	oom_err := tape.Error(runtime.Allocator_Error.Out_Of_Memory)

	// Fresh budget: backing OOM passes through; only `.Out_Of_Memory` maps when refused.
	fresh := hook.Memory_Budget{backing = mem.arena_allocator(&arena), limit = 1024}
	_, ferr := runtime.mem_alloc(512, 8, hook.memory_budget(&fresh))
	testing.expect_value(t, ferr, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, !fresh.refused)
	testing.expect_value(t, hook.memory_budget_error(&fresh, ferr), oom_err)

	// Latched refusal survives `.Free_All`/`.Query_Features` `.Mode_Not_Implemented` and subsequent backing OOMs.
	mem.arena_init(&arena, buf[:32])
	m := hook.Memory_Budget{backing = {no_query_arena_proc, &arena}, limit = 64}
	a := hook.memory_budget(&m)
	_, oom := runtime.mem_alloc(128, 8, a)
	testing.expect_value(t, oom, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, m.refused)
	testing.expect_value(t, runtime.mem_free_all(a), runtime.Allocator_Error.Mode_Not_Implemented)
	testing.expect(t, !hook.allocator_has_free(a) && m.refused)
	testing.expect_value(t, hook.memory_budget_error(&m, oom), exceeded)
	_, backing_oom := runtime.mem_alloc(48, 8, a)
	testing.expect_value(t, backing_oom, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, m.refused)
	testing.expect_value(t, hook.memory_budget_error(&m, backing_oom), exceeded)

	// Non-OOM values pass through unchanged even when `refused` is set.
	testing.expect_value(t, hook.memory_budget_error(&m, nil), nil)
	fault := tape.Fault{at = 3, kind = .Bad_Char}
	got, is_fault := hook.memory_budget_error(&m, fault).(tape.Fault)
	testing.expect(t, is_fault && got.at == 3 && got.kind == .Bad_Char)
	steps := tape.Exceeded{at = 5, kind = .Steps}
	testing.expect_value(t, hook.memory_budget_error(&m, steps), tape.Error(steps))
}

// Freeing everything leaves a budget holding nothing.
@(test)
memory_budget_frees_all_at_once :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Arena
	buffer: [1024]u8
	mem.arena_init(&arena, buffer[:])
	m := hook.Memory_Budget {
		backing = mem.arena_allocator(&arena),
		limit   = 100,
	}
	a := hook.memory_budget(&m)
	_, err := runtime.mem_alloc(70, 8, a)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, 70)
	testing.expect_value(t, runtime.mem_free_all(a), nil)
	testing.expect_value(t, m.held, 0)
	_, err = runtime.mem_alloc(100, 8, a)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, 100)
}

// A budget with no backing allocator refuses with `.Out_Of_Memory` and holds nothing.
@(test)
memory_budget_without_a_backing_gives_nothing :: proc(t: ^testing.T) {
	testkit.deadline(t)
	m := hook.Memory_Budget{limit = 100}
	p, err := runtime.mem_alloc(8, 8, hook.memory_budget(&m))
	testing.expect(t, p == nil && err == .Out_Of_Memory && m.held == 0 && !m.refused)
}

@(private = "file")
noop_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	return nil, nil
}

@(private = "file")
no_query_arena_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	if mode == .Free_All || mode == .Query_Features || mode == .Query_Info {
		return nil, .Mode_Not_Implemented
	}
	if data == nil {
		return nil, nil
	}
	a := mem.arena_allocator((^mem.Arena)(data))
	return a.procedure(a.data, mode, size, alignment, old_memory, old_size, loc)
}

// Two budgets that are peers hold one limit between them, whatever each one's backing.
@(test)
memory_budget_peers_share_a_limit :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a, b: hook.Memory_Budget
	a = {backing = context.allocator, limit = 100, peer = &b}
	b = {backing = context.allocator, limit = 100, peer = &a}
	first, err := runtime.mem_alloc(60, 8, hook.memory_budget(&a))
	testing.expect_value(t, err, nil)
	_, err = runtime.mem_alloc(41, 8, hook.memory_budget(&b))
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, b.refused && !a.refused)
	testing.expect_value(t, hook.memory_budget_error(&a, runtime.Allocator_Error.Out_Of_Memory), tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}))
	second, serr := runtime.mem_alloc(40, 8, hook.memory_budget(&b))
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, runtime.mem_free_with_size(raw_data(first), 60, hook.memory_budget(&a)), nil)
	testing.expect_value(t, runtime.mem_free_with_size(raw_data(second), 40, hook.memory_budget(&b)), nil)
}

// `hook.scratch` defaults to the runtime's heap, uses `Options.scratch` directly with no budget, shares one limit
// through `Read_Budget`, and never writes `peer` or `refused` into a caller's `Memory_Budget`.
@(test)
scratch_counts_without_mutating_caller_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Arena
	backing: [256]u8
	mem.arena_init(&arena, backing[:])
	arena_a := mem.arena_allocator(&arena)

	// Unset scratch takes the runtime's heap (or fallback when freestanding).
	local: hook.Memory_Budget
	testing.expect(t, hook.scratch({}, arena_a, &local).procedure == runtime.default_allocator_proc)
	got_fb := hook.scratch_backing({}, arena_a)
	when ODIN_DEFAULT_TO_NIL_ALLOCATOR || ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
		testing.expect(t, got_fb == arena_a)
	} else {
		testing.expect(t, got_fb.procedure == runtime.default_allocator_proc)
	}

	// Explicit scratch with no budget returns `opts.scratch` untouched.
	caller_m := hook.Memory_Budget{backing = context.allocator, limit = 100}
	caller_a := hook.memory_budget(&caller_m)
	testing.expect(t, hook.scratch({scratch = arena_a}, caller_a, &local).procedure == arena_a.procedure)
	testing.expect(t, caller_m.peer == nil && !caller_m.refused)

	// Explicit scratch with a budget over a caller's `Memory_Budget` counts against its `held` without writing into it.
	held, err := runtime.mem_alloc(60, 8, caller_a)
	testing.expect_value(t, err, nil)
	defer runtime.mem_free_with_size(raw_data(held), 60, caller_a)
	local = {}
	sc := hook.scratch({budget = {memory = 100}, scratch = context.allocator}, caller_a, &local)
	_, err = runtime.mem_alloc(41, 8, sc)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, caller_m.peer == nil && !caller_m.refused && local.refused)
	testing.expect_value(t, hook.memory_budget_error(&local, err), tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}))
}

// `memory_budget_error` walks the same 2-hop peer chain as `budget_held` (such as `scratch` chained over a symmetric
// pair) and maps only `.Out_Of_Memory` to `Exceeded`, never other `Allocator_Error` variants under a sticky `refused`.
@(test)
memory_budget_error_two_hops_and_exact_oom :: proc(t: ^testing.T) {
	testkit.deadline(t)
	blocks, lists: hook.Memory_Budget
	lists = {backing = context.allocator, limit = 100, peer = &blocks}
	blocks = {backing = context.allocator, limit = 100, peer = &lists}
	lists_a := hook.memory_budget(&lists)
	blocks_a := hook.memory_budget(&blocks)

	// Chain a local scratch budget over `lists` (which has peer `blocks` with a different backing).
	arena: mem.Arena
	buf: [256]u8
	mem.arena_init(&arena, buf[:])
	tree: hook.Memory_Budget
	_ = hook.scratch({budget = {memory = 100}, scratch = mem.arena_allocator(&arena)}, lists_a, &tree)
	testing.expect(t, tree.peer == &lists && lists.peer == &blocks)

	// Trigger a refusal two hops away on `blocks` (neither `tree` nor `lists` is refused).
	held, herr := runtime.mem_alloc(60, 8, lists_a)
	testing.expect_value(t, herr, nil)
	defer runtime.mem_free_with_size(raw_data(held), 60, lists_a)
	_, berr := runtime.mem_alloc(41, 8, blocks_a)
	testing.expect_value(t, berr, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, !tree.refused && !lists.refused && blocks.refused)
	testing.expect_value(t, hook.memory_budget_error(&tree, berr), tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}))

	// Sticky `refused` must not misclassify non-OOM allocator errors as memory budget exhaustion.
	testing.expect_value(t, hook.memory_budget_error(&blocks, runtime.Allocator_Error.Mode_Not_Implemented), tape.Error(runtime.Allocator_Error.Mode_Not_Implemented))
	testing.expect_value(t, hook.memory_budget_error(&tree, runtime.Allocator_Error.Invalid_Pointer), tape.Error(runtime.Allocator_Error.Invalid_Pointer))
}

// `hook.scratch` reuses `m.peer` only when its limit is at most `opts.budget.memory`; a tighter nested limit wraps
// `local` so the inner scratch enforces the tighter cap while still counting outer held bytes.
@(test)
scratch_enforces_tighter_nested_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	rb: hook.Read_Budget
	outer_opts := tape.Options{budget = {memory = 1000}, scratch = context.allocator}
	main_a, _ := hook.read_budget(&rb, outer_opts, context.allocator)

	// Equal or looser budget reuses `rb.scratch`.
	local: hook.Memory_Budget
	reused := hook.scratch({budget = {memory = 1000}, scratch = context.allocator}, main_a, &local)
	testing.expect(t, reused.data == &rb.scratch)

	// Tighter budget must not reuse `rb.scratch` (limit 1000); it enforces 200 in `local` and counts `rb.main.held`.
	held, herr := runtime.mem_alloc(60, 8, main_a)
	testing.expect_value(t, herr, nil)
	defer runtime.mem_free_with_size(raw_data(held), 60, main_a)

	local = {}
	tight := hook.scratch({budget = {memory = 200}, scratch = context.allocator}, main_a, &local)
	testing.expect(t, tight.data == &local)
	_, err := runtime.mem_alloc(141, 8, tight)
	testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect(t, local.refused)
	testing.expect_value(t, hook.memory_budget_error(&local, err), tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}))

	ok_block, ok_err := runtime.mem_alloc(140, 8, tight)
	testing.expect_value(t, ok_err, nil)
	testing.expect_value(t, runtime.mem_free_with_size(raw_data(ok_block), 140, tight), nil)
}

// Negative `size` or `old_size` passed to a budgeted allocator must clamp to 0 instead of wrapping `u64` and
// corrupting `m.held`.
@(test)
memory_budget_clamps_negative_sizes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	m := hook.Memory_Budget{backing = {noop_alloc_proc, nil}, limit = 100}
	a := hook.memory_budget(&m)

	// Hold 60 bytes first, then pass negative sizes to alloc, free, and resize.
	_, err := a.procedure(a.data, .Alloc, 60, 8, nil, 0)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, u64(60))

	_, err = a.procedure(a.data, .Alloc, -16, 8, nil, 0)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, u64(60))

	_, err = a.procedure(a.data, .Free, 0, 8, nil, -16)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, u64(60))

	_, err = a.procedure(a.data, .Resize, -8, 8, nil, 20)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, u64(40))

	_, err = a.procedure(a.data, .Resize, 10, 8, nil, -32)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, u64(50))
}

// `hook.took` passes errors through, accepts empty requests with nil pointers, and turns nil pointers on positive
// requests or any negative count/size into `.Out_Of_Memory`.
@(test)
took_validates_pointer_and_negative_sizes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	buf: [8]u8
	p := rawptr(&buf[0])

	testing.expect_value(t, hook.took(.Invalid_Argument, p, 8), runtime.Allocator_Error.Invalid_Argument)
	testing.expect_value(t, hook.took(.Out_Of_Memory, nil, 0), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, hook.took(.Mode_Not_Implemented, p, -1), runtime.Allocator_Error.Mode_Not_Implemented)

	testing.expect_value(t, hook.took(nil, nil, 0), nil)
	testing.expect_value(t, hook.took(nil, p, 0), nil)
	testing.expect_value(t, hook.took(nil, p, 8), nil)

	testing.expect_value(t, hook.took(nil, nil, 1), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, hook.took(nil, nil, -1), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, hook.took(nil, p, -1), runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, hook.took(nil, p, min(int)), runtime.Allocator_Error.Out_Of_Memory)
}

// `is_thread_safe_heap` recognizes only the runtime's thread-safe heap allocator (and never custom, budgeted, locked,
// or zero allocators).
@(test)
is_thread_safe_heap_classifies_allocators :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Arena
	buf: [64]u8
	mem.arena_init(&arena, buf[:])
	arena_a := mem.arena_allocator(&arena)

	when ODIN_OS != .Freestanding && ODIN_ARCH != .wasm32 && ODIN_ARCH != .wasm64p32 {
		testing.expect(t, hook.is_thread_safe_heap(runtime.heap_allocator()))
	}
	testing.expect(t, !hook.is_thread_safe_heap({}))
	testing.expect(t, !hook.is_thread_safe_heap(arena_a))

	mb := hook.Memory_Budget{backing = runtime.heap_allocator(), limit = 1024}
	testing.expect(t, !hook.is_thread_safe_heap(hook.memory_budget(&mb)))

	la: hook.Locked_Allocator
	hook.locked_allocator_init(&la, arena_a)
	testing.expect(t, !hook.is_thread_safe_heap(hook.locked_allocator(&la)))
}

// `allocator_has_free` detects per-block free support through wrappers (`Memory_Budget`, `Locked_Allocator`) and
// returns false for bump arenas, zero allocators, and allocators lacking `.Query_Features`.
@(test)
allocator_has_free_checks_features_and_wrappers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Arena
	buf: [64]u8
	mem.arena_init(&arena, buf[:])
	arena_a := mem.arena_allocator(&arena)

	testing.expect(t, !hook.allocator_has_free({}))
	testing.expect(t, !hook.allocator_has_free(arena_a))
	when !ODIN_DEFAULT_TO_NIL_ALLOCATOR && !ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
		testing.expect(t, hook.allocator_has_free(runtime.default_allocator()))
	}
	testing.expect(t, hook.allocator_has_free(runtime.heap_allocator()))

	mb_heap := hook.Memory_Budget{backing = runtime.heap_allocator(), limit = 1024}
	mb_arena := hook.Memory_Budget{backing = arena_a, limit = 1024}
	testing.expect(t, hook.allocator_has_free(hook.memory_budget(&mb_heap)))
	testing.expect(t, !hook.allocator_has_free(hook.memory_budget(&mb_arena)))

	la_arena: hook.Locked_Allocator
	hook.locked_allocator_init(&la_arena, arena_a)
	testing.expect(t, !hook.allocator_has_free(hook.locked_allocator(&la_arena)))

	testing.expect(t, !hook.allocator_has_free({no_query_arena_proc, nil}))
}

// `same_backing` matches identical allocators and direct symmetric `Read_Budget` peers over the same backing, and
// refuses distinct backings or asymmetric local scratch wrappers.
@(test)
same_backing_matches_identity_and_symmetric_peers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	a1, a2: mem.Arena
	b1, b2: [64]u8
	mem.arena_init(&a1, b1[:])
	mem.arena_init(&a2, b2[:])
	alloc1 := mem.arena_allocator(&a1)
	alloc2 := mem.arena_allocator(&a2)

	testing.expect(t, hook.same_backing(nil, alloc1, alloc1))
	testing.expect(t, !hook.same_backing(nil, alloc1, alloc2))

	// Symmetric Read_Budget with identical backings matches in either argument order.
	rb_same: hook.Read_Budget
	main_same, scratch_same := hook.read_budget(&rb_same, {budget = {memory = 256}, scratch = alloc1}, alloc1)
	testing.expect(t, hook.same_backing(&rb_same.main, main_same, scratch_same))
	testing.expect(t, hook.same_backing(&rb_same.main, scratch_same, main_same))
	testing.expect(t, !hook.same_backing(nil, main_same, scratch_same))

	// Symmetric Read_Budget with distinct backings does not match.
	rb_diff: hook.Read_Budget
	main_diff, scratch_diff := hook.read_budget(&rb_diff, {budget = {memory = 256}, scratch = alloc2}, alloc1)
	testing.expect(t, !hook.same_backing(&rb_diff.main, main_diff, scratch_diff))
	testing.expect(t, !hook.same_backing(&rb_diff.main, scratch_diff, main_diff))

	// Asymmetric local scratch budget over a caller-owned Memory_Budget does not match in either direction.
	caller_m := hook.Memory_Budget{backing = alloc1, limit = 256}
	caller_a := hook.memory_budget(&caller_m)
	local: hook.Memory_Budget
	asym := hook.scratch({budget = {memory = 256}, scratch = alloc1}, caller_a, &local)
	testing.expect(t, !hook.same_backing(&caller_m, caller_a, asym))
	testing.expect(t, !hook.same_backing(&local, caller_a, asym))
}

// `Locked_Allocator` skips locking for nil, thread-safe heap, and already-locked backings, guards nil procedures
// safely, forwards every `Allocator_Mode` verbatim, and serializes concurrent worker threads over a non-thread-safe
// backing.
@(test)
locked_allocator_edges_forwarding_and_concurrency :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Nil backing must stay nil (no lock, no null-proc crash), and a locked view whose backing procedure is nil
	//    must refuse with `.Out_Of_Memory` rather than silently succeeding.
	nil_wrap: hook.Locked_Allocator
	hook.locked_allocator_init(&nil_wrap, {})
	testing.expect(t, !nil_wrap.use_lock)
	nil_a := hook.locked_allocator(&nil_wrap)
	testing.expect(t, nil_a.procedure == nil && nil_a.data == nil)
	p, err := runtime.mem_alloc(16, 8, nil_a)
	testing.expect(t, p == nil && err == nil)
	when ODIN_ARCH != .wasm32 && ODIN_ARCH != .wasm64p32 {
		nil_locked := hook.Locked_Allocator{use_lock = true}
		nil_la := hook.locked_allocator(&nil_locked)
		testing.expect(t, nil_la.procedure != nil)
		lp, lerr := runtime.mem_alloc(16, 8, nil_la)
		testing.expect(t, lp == nil)
		testing.expect_value(t, lerr, runtime.Allocator_Error.Out_Of_Memory)
	}

	// 2. Already-locked backing is not double-wrapped.
	arena: mem.Arena
	buf: [4096]u8
	mem.arena_init(&arena, buf[:])
	arena_a := mem.arena_allocator(&arena)
	outer1, outer2: hook.Locked_Allocator
	hook.locked_allocator_init(&outer1, arena_a)
	a1 := hook.locked_allocator(&outer1)
	testing.expect(t, outer1.use_lock && a1.procedure != arena_a.procedure)
	hook.locked_allocator_init(&outer2, a1)
	testing.expect(t, !outer2.use_lock && hook.locked_allocator(&outer2) == a1)

	// 3. Every `Allocator_Mode` forwards verbatim through `Locked_Allocator`.
	Recorder :: struct { backing: runtime.Allocator, seen: runtime.Allocator_Mode_Set }
	rec_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
		r := (^Recorder)(data)
		r.seen += {mode}
		if mode == .Query_Info {
			if info := (^runtime.Allocator_Query_Info)(old_memory); info != nil {
				info.size, info.alignment = 32, 8
			}
			return nil, nil
		}
		return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	rec := Recorder{backing = runtime.heap_allocator()}
	rec_wrap: hook.Locked_Allocator
	hook.locked_allocator_init(&rec_wrap, {rec_proc, &rec})
	ra := hook.locked_allocator(&rec_wrap)

	b0, e0 := runtime.mem_alloc(16, 8, ra)
	testing.expect_value(t, e0, nil)
	b0, e0 = runtime.mem_resize(raw_data(b0), 16, 32, 8, ra)
	testing.expect_value(t, e0, nil)
	b0, e0 = runtime.non_zero_mem_resize(raw_data(b0), 32, 48, 8, ra)
	testing.expect_value(t, e0, nil)
	testing.expect_value(t, runtime.mem_free_with_size(raw_data(b0), 48, ra), nil)
	b1, e1 := runtime.mem_alloc_non_zeroed(24, 8, ra)
	testing.expect_value(t, e1, nil)
	testing.expect_value(t, runtime.mem_free_with_size(raw_data(b1), 24, ra), nil)
	testing.expect_value(t, runtime.mem_free_all(ra), runtime.Allocator_Error.Mode_Not_Implemented)
	testing.expect(t, hook.allocator_has_free(ra))
	qi: runtime.Allocator_Query_Info
	_, qi_err := ra.procedure(ra.data, .Query_Info, 0, 0, &qi, 0)
	testing.expect(t, qi_err == nil && qi.size == 32 && qi.alignment == 8)
	ALL_MODES :: runtime.Allocator_Mode_Set{.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free, .Free_All, .Query_Features, .Query_Info}
	testing.expect_value(t, rec.seen, ALL_MODES)

	// 4. Concurrent multi-thread stress against a non-thread-safe backing (arena + non-atomic counter).
	WORKERS :: 4
	ITERS :: 250
	Stress_Backing :: struct { arena: mem.Arena, count: int }
	stress_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
		s := (^Stress_Backing)(data)
		s.count += 1
		a := mem.arena_allocator(&s.arena)
		return a.procedure(a.data, mode, size, alignment, old_memory, old_size, loc)
	}
	arena_mem, merr := make([]u8, WORKERS * ITERS * 32)
	testing.expect_value(t, merr, nil)
	defer delete(arena_mem)
	sb: Stress_Backing
	mem.arena_init(&sb.arena, arena_mem)
	stress_wrap: hook.Locked_Allocator
	hook.locked_allocator_init(&stress_wrap, {stress_proc, &sb})
	sa := hook.locked_allocator(&stress_wrap)
	Worker_Data :: struct { a: runtime.Allocator, ok: bool, id: u8 }
	worker_fn :: proc(th: ^thread.Thread) {
		wd := (^Worker_Data)(th.data)
		wd.ok = true
		for i in 0 ..< ITERS {
			blk, berr := runtime.mem_alloc_non_zeroed(16, 8, wd.a)
			if berr != nil || len(blk) != 16 { wd.ok = false; return }
			blk[0], blk[15] = wd.id, u8(i)
		}
	}
	threads: [WORKERS]^thread.Thread
	wdata: [WORKERS]Worker_Data
	for i in 0 ..< WORKERS {
		wdata[i] = {a = sa, id = u8(i + 1)}
		threads[i] = thread.create(worker_fn)
		threads[i].data = &wdata[i]
		thread.start(threads[i])
	}
	for i in 0 ..< WORKERS {
		thread.destroy(threads[i])
		testing.expect(t, wdata[i].ok)
	}
	testing.expect_value(t, sb.count, WORKERS * ITERS)
}

// Nested `hook.scratch` calls over an already-peered scratch budget reuse the existing budget instead of creating a
// disconnected third `Memory_Budget` (preventing 2x `Budget.memory` leaks when a walk derives scratch from scratch).
@(test)
scratch_does_not_double_wrap_peered_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	arena: mem.Arena
	buf: [256]u8
	mem.arena_init(&arena, buf[:])
	arena_a := mem.arena_allocator(&arena)

	// 1. Distinct caller (arena) and scratch (context.allocator): nested `scratch` reuses `&rb.scratch` directly.
	rb: hook.Read_Budget
	opts := tape.Options{budget = {memory = 100}, scratch = context.allocator}
	main_a, sc1 := hook.read_budget(&rb, opts, arena_a)
	local2: hook.Memory_Budget
	testing.expect(t, sc1.data == &rb.scratch)
	sc2 := hook.scratch(opts, sc1, &local2)
	testing.expect(t, sc2 == sc1)
	testing.expect(t, local2.limit == 0)

	// Hold 60 B via nested `sc2`; `main_a` must see all 60 B and refuse 41 B (no 2x leak).
	sblk, serr := runtime.mem_alloc(60, 8, sc2)
	testing.expect_value(t, serr, nil)
	defer runtime.mem_free_with_size(raw_data(sblk), 60, sc2)
	_, merr := runtime.mem_alloc(41, 8, main_a)
	testing.expect_value(t, merr, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, hook.memory_budget_error(&rb.main, merr), tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}))
	testing.expect_value(t, hook.memory_budget_error(&local2, merr), tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}))

	// 2. Identical caller == scratch: nested `scratch` stays inside `rb` (never wraps `local2`), enforcing 1x cap.
	rb2: hook.Read_Budget
	main2, sc2a := hook.read_budget(&rb2, opts, context.allocator)
	l2b: hook.Memory_Budget
	sc2b := hook.scratch(opts, sc2a, &l2b)
	testing.expect(t, sc2b.data != &l2b && l2b.limit == 0)
	b2, e2 := runtime.mem_alloc(60, 8, sc2b)
	testing.expect_value(t, e2, nil)
	defer runtime.mem_free_with_size(raw_data(b2), 60, sc2b)
	_, m2err := runtime.mem_alloc(41, 8, main2)
	testing.expect_value(t, m2err, runtime.Allocator_Error.Out_Of_Memory)
	testing.expect_value(t, hook.memory_budget_error(&rb2.main, m2err), tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}))

	// 3. Asymmetric local scratch over a standalone caller `Memory_Budget`: second `scratch` reuses `local1`
	//    without mutating `caller_m` and without creating a 3-hop chain.
	caller_m := hook.Memory_Budget{backing = context.allocator, limit = 100}
	caller_a := hook.memory_budget(&caller_m)
	asym1, asym2: hook.Memory_Budget
	a_sc1 := hook.scratch(opts, caller_a, &asym1)
	testing.expect(t, a_sc1.data == &asym1)
	a_sc2 := hook.scratch(opts, a_sc1, &asym2)
	testing.expect(t, a_sc2 == a_sc1 && asym2.limit == 0)
	testing.expect(t, caller_m.peer == nil && !caller_m.refused)

	// 4. Passing `local == nil` or `local == m` returns `allocator` safely without crashing or self-cycling.
	testing.expect(t, hook.scratch(opts, caller_a, nil) == caller_a)
	testing.expect(t, hook.scratch(opts, caller_a, &caller_m) == caller_a)
	testing.expect(t, caller_m.peer == nil)

	// 5. Passing `local == &rb.scratch` (aliasing `m.peer`) must not clobber `rb.scratch`.
	rb3: hook.Read_Budget
	main3, _ := hook.read_budget(&rb3, opts, arena_a)
	sc3 := hook.scratch(opts, main3, &rb3.scratch)
	testing.expect(t, sc3.data == &rb3.scratch && rb3.scratch.limit == 100 && rb3.scratch.backing == context.allocator)
}

// Concurrent threads sharing a `Memory_Budget` over a thread-safe heap allocator keep exact atomic `held` accounting
// and latch `refused` without data races.
@(test)
memory_budget_concurrent_atomic_accounting :: proc(t: ^testing.T) {
	testkit.deadline(t)
	WORKERS :: 4
	ITERS :: 128

	m := hook.Memory_Budget {
		backing = runtime.heap_allocator(),
		limit   = 1024 * 1024,
	}
	tight := hook.Memory_Budget {
		backing = runtime.heap_allocator(),
		limit   = 64,
	}
	cap_m := hook.Memory_Budget{backing = runtime.heap_allocator(), limit = 256}

	Worker_Data :: struct {
		alloc: runtime.Allocator,
		tight: runtime.Allocator,
		cap_a: runtime.Allocator,
		ok:    bool,
	}
	wdata: [WORKERS]Worker_Data
	threads: [WORKERS]^thread.Thread
	for i in 0 ..< WORKERS {
		wdata[i] = {
			alloc = hook.memory_budget(&m),
			tight = hook.memory_budget(&tight),
			cap_a = hook.memory_budget(&cap_m),
		}
		th := thread.create(proc(th: ^thread.Thread) {
			w := (^Worker_Data)(th.data)
			w.ok = true
			for k in 0 ..< ITERS {
				sz := 32 + (k & 7) * 16
				p, err := runtime.mem_alloc_non_zeroed(sz, 8, w.alloc)
				if err != nil {
					w.ok = false
					return
				}
				p2, err2 := runtime.non_zero_mem_resize(raw_data(p), sz, sz * 2, 8, w.alloc)
				if err2 != nil {
					_ = runtime.mem_free_with_size(raw_data(p), sz, w.alloc)
					w.ok = false
					return
				}
				p3, err3 := runtime.non_zero_mem_resize(raw_data(p2), sz * 2, sz, 8, w.alloc)
				if err3 != nil {
					_ = runtime.mem_free_with_size(raw_data(p2), sz * 2, w.alloc)
					w.ok = false
					return
				}
				_ = runtime.mem_free_with_size(raw_data(p3), sz, w.alloc)

				if _, terr := runtime.mem_alloc(128, 8, w.tight); terr != .Out_Of_Memory {
					w.ok = false
					return
				}
				if cb, cerr := runtime.mem_alloc_non_zeroed(128, 8, w.cap_a); cerr == nil {
					if intrinsics.atomic_load_explicit(&(^hook.Memory_Budget)(w.cap_a.data).held, .Relaxed) > 256 {
						w.ok = false
					}
					_ = runtime.mem_free_with_size(raw_data(cb), 128, w.cap_a)
				}
			}
		})
		th.data = &wdata[i]
		threads[i] = th
		thread.start(th)
	}
	for i in 0 ..< WORKERS {
		thread.destroy(threads[i])
		testing.expect(t, wdata[i].ok)
	}
	testing.expect_value(t, m.held, u64(0))
	testing.expect(t, !m.refused)
	testing.expect_value(t, tight.held, u64(0))
	testing.expect(t, tight.refused)
	testing.expect_value(t, cap_m.held, u64(0))
	testing.expect_value(t, hook.memory_budget_error(&tight, runtime.Allocator_Error.Out_Of_Memory), tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}))
}

// `memory_budget_atomic_proc` saturates `m.held` via CAS without transient `u64` wraparound when `held < old_size`,
// matches `memory_budget_proc` on equal-size resize of an untracked block, and never trips spurious OOMs on concurrent
// allocators under `Free` / `Free_All` races.
@(test)
memory_budget_atomic_underflow_and_eq_resize :: proc(t: ^testing.T) {
	testkit.deadline(t)
	la: hook.Locked_Allocator
	hook.locked_allocator_init(&la, {noop_alloc_proc, nil})
	m := hook.Memory_Budget{
		backing = hook.locked_allocator(&la),
		limit   = 1000,
	}
	a := hook.memory_budget(&m)

	// 1. Freeing more than `m.held` saturates cleanly at 0.
	_, err := a.procedure(a.data, .Alloc, 20, 8, nil, 0)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, u64(20))
	_, err = a.procedure(a.data, .Free, 0, 8, nil, 50)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, u64(0))

	// 2. Shrinking resize when `m.held < old_size` sets `m.held` to `size`.
	_, err = a.procedure(a.data, .Alloc, 5, 8, nil, 0)
	testing.expect_value(t, err, nil)
	_, err = a.procedure(a.data, .Resize, 12, 8, nil, 40)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, u64(12))

	// 3. Equal-size resize when `m.held < old_size` matches `memory_budget_proc` (`cur - min(cur, old) + size == size`).
	_, err = a.procedure(a.data, .Resize, 30, 8, nil, 30)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, m.held, u64(30))
	testing.expect(t, !m.refused)

	// 4. Concurrent underflow frees alongside an allocator with generous headroom must never observe wrapped `m.held`.
	Race_Data :: struct {
		a:  runtime.Allocator,
		ok: bool,
	}
	rd_free := Race_Data{a = a, ok = true}
	rd_alloc := Race_Data{a = a, ok = true}
	t1 := thread.create(proc(th: ^thread.Thread) {
		rd := (^Race_Data)(th.data)
		for _ in 0 ..< 5000 {
			_, _ = rd.a.procedure(rd.a.data, .Free, 0, 8, nil, 100)
			_, _ = rd.a.procedure(rd.a.data, .Resize, 16, 8, nil, 80)
		}
	})
	t2 := thread.create(proc(th: ^thread.Thread) {
		rd := (^Race_Data)(th.data)
		for _ in 0 ..< 5000 {
			_, aerr := rd.a.procedure(rd.a.data, .Alloc, 16, 8, nil, 0)
			if aerr != nil {
				rd.ok = false
				return
			}
			_, _ = rd.a.procedure(rd.a.data, .Free, 0, 8, nil, 16)
		}
	})
	t1.data = &rd_free
	t2.data = &rd_alloc
	thread.start(t1)
	thread.start(t2)
	thread.destroy(t1)
	thread.destroy(t2)
	testing.expect(t, rd_alloc.ok)
	testing.expect(t, !m.refused)
}

@(test)
refused_gate_nil_and_short_alloc :: proc(t: ^testing.T) {
	testkit.deadline(t)
	g0: hook.Refused_Gate
	_, e0 := runtime.mem_alloc(8, 8, hook.refused_gate(&g0))
	testing.expect_value(t, e0, runtime.Allocator_Error.Out_Of_Memory)
	m := hook.Memory_Budget{backing = context.allocator, limit = 1024}
	sr := testkit.Short_Resize_Alloc{backing = hook.memory_budget(&m), mode = .One_Short, sticky = true}
	g := hook.Refused_Gate{backing = testkit.short_resize_allocator(&sr)}
	_, e1 := runtime.mem_alloc(16, 8, hook.refused_gate(&g))
	testing.expect(t, g.refused && e1 == .Out_Of_Memory && m.held == 0)
}

@(test)
spill_arena_edge_cases :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// 1. room == nil and zero-size allocations do not panic or bad-free.
	{
		sa := hook.Spill_Arena{fallback = context.allocator}
		a := hook.spill_allocator(&sa)
		p0, e0 := make([]byte, 0, a)
		testing.expect_value(t, e0, mem.Allocator_Error.None)
		delete(p0, a)
		p1, e1 := make([]byte, 16, a)
		testing.expect_value(t, e1, mem.Allocator_Error.None)
		testing.expect(t, sa.spilled)
		testing.expect(t, hook.allocator_has_free(a))
		delete(p1, a)
	}
	// 2. Zero or nil fallback never crashes on spill or `.Query_Features`, and advertises `.Free` iff fallback does.
	zero: mem.Allocator
	for fb in ([?]mem.Allocator{zero, mem.nil_allocator()}) {
		room: [16]u8
		sa: hook.Spill_Arena
		hook.spill_arena_init(&sa, room[:], fb)
		salloc := hook.spill_allocator(&sa)
		testing.expect(t, !hook.allocator_has_free(salloc))
		buf, serr := mem.alloc_bytes(64, 8, salloc)
		testing.expect(t, buf == nil && serr == .Out_Of_Memory)
	}
	// 3. Negative `old_size` on inside-room resize returns `.Invalid_Argument`; short fallback allocs/resizes are freed.
	Stub :: struct { buf: [8]u8, frees: int }
	stub_proc :: proc(d: rawptr, m: runtime.Allocator_Mode, sz, al: int, old: rawptr, osz: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
		s := (^Stub)(d)
		if m == .Free { s.frees += 1; return nil, nil }
		return s.buf[:min(max(sz, 1), 4)], nil
	}
	room: [16]u8
	sa: hook.Spill_Arena
	stub: Stub
	hook.spill_arena_init(&sa, room[:], {stub_proc, &stub})
	salloc := hook.spill_allocator(&sa)
	in_b, in_e := runtime.mem_alloc(8, 8, salloc)
	testing.expect_value(t, in_e, nil)
	_, r1 := runtime.mem_resize(raw_data(in_b), -1, 16, 8, salloc)
	_, r2 := runtime.non_zero_mem_resize(raw_data(in_b), -1, 16, 8, salloc)
	testing.expect(t, r1 == .Invalid_Argument && r2 == .Invalid_Argument)
	_, se1 := runtime.mem_alloc(32, 8, salloc)
	ext: [4]u8
	_, se2 := runtime.mem_resize(raw_data(ext[:]), 4, 16, 8, salloc)
	testing.expect(t, se1 == .Out_Of_Memory && se2 == .Out_Of_Memory && stub.frees == 2)
}
