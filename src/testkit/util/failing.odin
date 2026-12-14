package util

import "base:runtime"
import "core:mem"

// An allocator over `backing` that refuses its `fail_at`th allocation, counting from 0, with `.Out_Of_Memory` (and every
// subsequent allocation when `sticky` is true). A negative `fail_at` refuses none. `count` is the allocations asked for,
// and `failed` whether one was refused, so a sweep over `fail_at` ends at the first run that refuses none.
Failing :: struct {
	backing: runtime.Allocator,
	count:   int,
	fail_at: int,
	failed:  bool,
	sticky:  bool,
}

failing_allocator :: proc(f: ^Failing) -> runtime.Allocator {
	return {failing_proc, f}
}

// An allocator that refuses every mode with `.Mode_Not_Implemented`, for testing fallback paths.
unknown_allocator :: proc() -> runtime.Allocator {
	return {unknown_alloc_proc, nil}
}

// An allocator that refuses every call with `.Out_Of_Memory`.
refusing_allocator :: proc() -> runtime.Allocator {
	return {refusing_alloc_proc, nil}
}

@(private = "file")
unknown_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	return nil, .Mode_Not_Implemented
}

@(private = "file")
refusing_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		hit := f.fail_at >= 0 && (f.count - 1 >= f.fail_at if f.sticky else f.count - 1 == f.fail_at)
		if hit {
			f.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// What `sweep_failures` found: the runs it made, the allocations it refused, and the runs that ended with a block
// still live or freed twice, the first of them at `first_bad`, -1 when none did.
Sweep :: struct {
	runs, refused, bad: int,
	first_bad:          int,
}

// Runs `read` with a failing allocator over a tracking one for each `fail_at` from 0 up to the first run that refuses
// none. `read` frees what it made.
sweep_failures :: proc(read: proc(data: rawptr, a: runtime.Allocator), data: rawptr, limit := 4000) -> (s: Sweep) {
	s.first_bad = -1
	for n in 0 ..< limit {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		f := Failing{backing = mem.tracking_allocator(&track), fail_at = n}
		read(data, failing_allocator(&f))
		if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
			s.bad += 1
			if s.first_bad < 0 {
				s.first_bad = n
			}
		}
		mem.tracking_allocator_destroy(&track)
		s.runs += 1
		if !f.failed {
			break
		}
		s.refused += 1
	}
	return
}

// An allocator over `backing` that moves every block it resizes and fills each block it leaves or frees with
// `POISON` before freeing it (a backing with no free keeps it), so a pointer kept across a growth reads garbage.
Poisoning :: struct {
	backing: runtime.Allocator,
}

POISON :: 0xA5

poisoning_allocator :: proc(p: ^Poisoning) -> runtime.Allocator {
	return {poisoning_proc, p}
}

@(private = "file")
poisoning_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	p := (^Poisoning)(data)
	#partial switch mode {
	case .Resize, .Resize_Non_Zeroed:
		if old_memory == nil || size == 0 { break }
		out, err := p.backing.procedure(p.backing.data, .Alloc if mode == .Resize else .Alloc_Non_Zeroed, size, alignment, nil, 0, loc)
		if err != nil { return nil, err }
		mem.copy(raw_data(out), old_memory, min(size, old_size))
		mem.set(old_memory, POISON, old_size)
		p.backing.procedure(p.backing.data, .Free, 0, 0, old_memory, old_size, loc)
		return out, nil
	case .Free:
		if old_memory != nil { mem.set(old_memory, POISON, old_size) }
	}
	return p.backing.procedure(p.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

Short_Mode :: enum u8 {
	Nil_Slice,   // returns `(nil, nil)`
	One_Short,   // allocates `max(size - 1, 1)` bytes
	Half_Capped, // frees `old_memory` on resize, allocates `min(max(size / 2, 1), cap_bytes > 0 ? cap_bytes : 64)`
	Capped,      // frees `old_memory` on resize, allocates `min(max(size - 1, cap_bytes), cap_bytes)`
}

// An allocator over `backing` that returns a short slice on its `short_at`th allocation (0-indexed; sticky when
// `sticky` is true, or only on `short_at` when false). Includes `.Resize`/`.Resize_Non_Zeroed` when `include_resize`.
Short_Resize_Alloc :: struct {
	backing:        runtime.Allocator,
	short_at:       int,
	count:          int,
	mode:           Short_Mode,
	cap_bytes:      int,
	sticky:         bool,
	include_resize: bool,
}

short_resize_allocator :: proc(s: ^Short_Resize_Alloc) -> runtime.Allocator {
	return {short_resize_proc, s}
}

@(private = "file")
short_resize_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Short_Resize_Alloc)(data)
	is_alloc := mode == .Alloc || mode == .Alloc_Non_Zeroed
	is_resize := mode == .Resize || mode == .Resize_Non_Zeroed
	if is_alloc || (s.include_resize && is_resize) {
		idx := s.count
		s.count += 1
		hit := idx >= s.short_at if s.sticky else idx == s.short_at
		if hit {
			switch s.mode {
			case .Nil_Slice:
				return nil, nil
			case .One_Short:
				return s.backing.procedure(s.backing.data, mode, max(size - 1, 1), alignment, old_memory, old_size, loc)
			case .Half_Capped:
				lim := s.cap_bytes if s.cap_bytes > 0 else 64
				tiny := min(max(size / 2, 1), lim)
				if is_resize {
					_, _ = s.backing.procedure(s.backing.data, .Free, 0, alignment, old_memory, old_size, loc)
				}
				return s.backing.procedure(s.backing.data, .Alloc_Non_Zeroed, tiny, alignment, nil, 0, loc)
			case .Capped:
				kept := min(max(size - 1, s.cap_bytes), s.cap_bytes)
				if is_resize {
					_, _ = s.backing.procedure(s.backing.data, .Free, 0, alignment, old_memory, old_size, loc)
				}
				return s.backing.procedure(s.backing.data, .Alloc_Non_Zeroed, kept, alignment, nil, 0, loc)
			}
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// An allocator over `backing` that tracks net live bytes via `held` (`+len(res)` on alloc, `-old_size` on free)
// and optionally refuses `.Resize`/`.Resize_Non_Zeroed` with `.Mode_Not_Implemented` when `no_resize` is true.
Sized_Alloc :: struct {
	backing:   runtime.Allocator,
	held:      int,
	no_resize: bool,
}

sized_allocator :: proc(s: ^Sized_Alloc) -> runtime.Allocator {
	return {sized_alloc_proc, s}
}

@(private = "file")
sized_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Sized_Alloc)(data)
	if s.no_resize && (mode == .Resize || mode == .Resize_Non_Zeroed) {
		return nil, .Mode_Not_Implemented
	}
	res, err := s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err == nil {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			s.held += len(res)
		case .Free:
			s.held -= old_size
		}
	}
	return res, err
}
