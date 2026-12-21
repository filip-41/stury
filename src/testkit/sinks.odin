package testkit

import "base:runtime"
import "core:io"
import "core:mem"

// A sink that takes at most `limit` bytes of each write, which a writer that streams must go on writing from where it
// stopped, and keeps what it took.
Chunked :: struct {
	limit: int,
	taken: [dynamic]u8,
	calls: int,
}

// The writer of `c`, which takes at most `limit` bytes a call (clamped to at least 1).
chunked_sink :: proc(c: ^Chunked, limit: int, allocator := context.allocator) -> io.Writer {
	c^ = {limit = max(limit, 1)}
	c.taken.allocator = allocator
	return {chunked_proc, c}
}

// Frees what `c` kept.
chunked_destroy :: proc(c: ^Chunked) {
	delete(c.taken)
}

@(private = "file")
chunked_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []byte, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	c := (^Chunked)(data)
	#partial switch mode {
	case .Write:
		c.calls += 1
		k := min(len(p), c.limit)
		if _, e := append(&c.taken, ..p[:k]); e != nil {
			return 0, .Unknown
		}
		return i64(k), nil
	case .Query:
		return io.query_utility({.Write, .Query})
	}
	return 0, .Empty
}

// A sink whose every call fails with `io.Error.EOF`.
eof_sink :: proc() -> io.Writer {
	return {
		procedure = proc(data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
			return 0, .EOF
		},
	}
}

// A sink that discards every write and succeeds.
nop_sink :: proc() -> io.Writer {
	return {
		procedure = proc(data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
			return i64(len(p)), .None
		},
	}
}

// Allocator wrapper that returns a short block (64 bytes, `< write.ROOM_MAX`) after `fail_after` resizes so
// `write.room` drops `out.buf` to `nil` and returns `nil`, exercising NULL-safe OOM bailout paths.
Short_Resize_Alloc :: struct {
	backing:    runtime.Allocator,
	resizes:    int,
	fail_after: int,
}

short_resize_allocator :: proc(s: ^Short_Resize_Alloc) -> runtime.Allocator {
	return {
		data = s,
		procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
			s := (^Short_Resize_Alloc)(data)
			if mode == .Resize || mode == .Resize_Non_Zeroed {
				s.resizes += 1
				if s.resizes > s.fail_after && size > 64 {
					tiny, err := runtime.mem_alloc_non_zeroed(64, max(alignment, 1), s.backing, loc)
					if err != nil {
						return nil, err
					}
					kept := min(old_size, 64)
					if old_memory != nil {
						if kept > 0 {
							mem.copy(raw_data(tiny), old_memory, kept)
						}
						runtime.mem_free_with_size(old_memory, old_size, s.backing, loc)
					}
					if mode == .Resize && kept < 64 {
						mem.zero(&tiny[kept], 64 - kept)
					}
					return tiny, nil
				}
			}
			return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
		},
	}
}

// Single-buffer output allocator: only supports one live output buffer (alloc once, resize in place).
// Any transient scratch allocated from this allocator increments `allocs > 1` or frees prematurely.
Single_Buf_Alloc :: struct {
	buf:     []u8,
	allocs:  int,
	resizes: int,
	frees:   int,
}

single_buf_allocator :: proc(s: ^Single_Buf_Alloc) -> runtime.Allocator {
	return {
		data = s,
		procedure = proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
			s := (^Single_Buf_Alloc)(data)
			#partial switch mode {
			case .Alloc, .Alloc_Non_Zeroed:
				s.allocs += 1
				if size > len(s.buf) {
					return nil, .Out_Of_Memory
				}
				return s.buf[:size], nil
			case .Resize, .Resize_Non_Zeroed:
				s.resizes += 1
				if size > len(s.buf) {
					return nil, .Out_Of_Memory
				}
				return s.buf[:size], nil
			case .Free:
				s.frees += 1
			}
			return nil, nil
		},
	}
}
