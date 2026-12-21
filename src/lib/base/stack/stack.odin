package stack

import "base:builtin"
import "base:intrinsics"
import "base:runtime"

// Inline stack/staging buffer with dynamic spill for iterative traversals and parsers.
// `buf` is indexed via multi-pointer when not copying on spill so escape analysis does not
// track per-element paths through an embedded struct array.
Small_Stack :: struct($T: typeid, $N: int) {
	buf: [N]T,
	sp:  int,
	dyn: [dynamic]T,
}

len :: #force_inline proc "contextless" (s: ^Small_Stack($T, $N)) -> int {
	return s.sp + builtin.len(s.dyn)
}

top :: #force_inline proc "contextless" (s: ^Small_Stack($T, $N)) -> ^T #no_bounds_check {
	return &s.dyn[builtin.len(s.dyn) - 1] if builtin.len(s.dyn) > 0 else &(([^]T)(rawptr(&s.buf))[s.sp - 1])
}

slice :: #force_inline proc "contextless" (s: ^Small_Stack($T, $N), base: int) -> []T {
	return s.dyn[base:] if cap(s.dyn) > 0 else s.buf[base:s.sp]
}

shrink :: #force_inline proc "contextless" (s: ^Small_Stack($T, $N), base: int) {
	if cap(s.dyn) > 0 {
		(^runtime.Raw_Dynamic_Array)(&s.dyn).len = base
	} else {
		s.sp = base
	}
}

pop :: #force_inline proc "contextless" (s: ^Small_Stack($T, $N)) {
	if builtin.len(s.dyn) > 0 {
		(^runtime.Raw_Dynamic_Array)(&s.dyn).len -= 1
	} else {
		s.sp -= 1
	}
}

push_dyn :: #force_inline proc(
	s: ^Small_Stack($T, $N),
	item: T,
	alloc: runtime.Allocator,
	$COPY_ON_SPILL: bool,
) -> runtime.Allocator_Error #no_bounds_check {
	if intrinsics.expect(cap(s.dyn) == 0 && s.sp < N, true) {
		([^]T)(rawptr(&s.buf))[s.sp] = item
		s.sp += 1
		return nil
	}
	return push_dyn_slow(s, item, alloc, COPY_ON_SPILL)
}

@(private = "file", cold)
push_dyn_slow :: #force_no_inline proc(
	s: ^Small_Stack($T, $N),
	item: T,
	alloc: runtime.Allocator,
	$COPY_ON_SPILL: bool,
) -> runtime.Allocator_Error {
	if cap(s.dyn) == 0 {
		if s.dyn.allocator.procedure == nil {
			s.dyn.allocator = alloc
		}
		if err := non_zero_reserve(&s.dyn, 2 * N); err != nil {
			return err
		}
		when COPY_ON_SPILL {
			_, _ = append(&s.dyn, ..s.buf[:s.sp])
			s.sp = 0
		}
	}
	_, err := append(&s.dyn, item)
	return err
}

@(cold)
drain :: #force_no_inline proc(s: ^Small_Stack($T, $N), ctx: $C, drop: proc(ctx: C, item: ^T)) {
	for k in 0 ..< s.sp {
		drop(ctx, &s.buf[k])
	}
	for &item in s.dyn {
		drop(ctx, &item)
	}
	delete(s.dyn)
}
