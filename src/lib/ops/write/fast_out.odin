package write

import "base:intrinsics"
import "base:runtime"
import "core:io"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared direct-buffer output state and inline scalar/growth helpers used by format direct marshalers
// and model dumpers. Hot cursor/error/scalar primitives are `#force_inline`; growth, stack-spill, and
// resync paths are `@(cold)` to keep hot paths small.

// Direct-buffer output wrapper over `Out` with an OOM scratch fallback and optional stack-first storage.
// Formats that need extra per-writer fields embed `using fast: write.Fast_Out`.
Fast_Out :: struct {
	out:         Out,
	oom_scratch: [^]u8,
	stack_buf:   [^]u8,
	on_stack:    bool,
}

// Starts `f` for direct marshaling or dumping, using `stack_buf` in stack-first mode when provided
// with no `sink`, else heap/sink storage via `out_start`. Returns the scratch allocator (`context.allocator` or `allocator`).
@(require_results)
fast_start :: #force_inline proc(
	f: ^Fast_Out,
	oom_scratch: [^]u8,
	allocator: runtime.Allocator,
	sink: io.Writer,
	hint := 0,
	stack_buf: []u8 = nil,
) -> (scratch: runtime.Allocator, err: runtime.Allocator_Error) {
	sb := raw_data(stack_buf) if len(stack_buf) > 0 else nil
	if len(stack_buf) > 0 && sink.procedure == nil {
		f.oom_scratch = oom_scratch if oom_scratch != nil else sb
		f.stack_buf = sb
		f.out = {buf = sb, size = len(stack_buf), allocator = allocator}
		f.on_stack = true
	} else {
		f.on_stack = false
		out_start(&f.out, allocator, sink, hint) or_return
		f.oom_scratch = oom_scratch if oom_scratch != nil else sb
		f.stack_buf = sb
	}
	scratch = context.allocator if context.allocator.procedure != nil else allocator
	return scratch, nil
}

// Maps direct-marshal outputs (`f.out.err`, `err`, `refusal`) into a single `Error`.
// Polymorphic over `$R` (`typed.Marshal_Refusal`) so `lib/ops/write` stays independent of `lib/ops/typed`.
@(require_results)
fast_marshal_err :: #force_inline proc "contextless" (f: ^Fast_Out, err: tape.Error, refusal, no_spelling: $R) -> Error {
	if f.out.err != nil {
		return f.out.err
	}
	if err != nil {
		return typed_error(err)
	}
	if refusal != {} {
		return Refused{0, .No_Spelling if refusal == no_spelling else .Malformed}
	}
	return nil
}

// Releases any heap buffer owned by `f` without flushing (no-op on buffer when still on stack).
fast_drop :: #force_inline proc(f: ^Fast_Out) {
	f.oom_scratch = nil
	if !f.on_stack {
		out_drop(&f.out)
	}
}

// Appends a single byte `c` to `f`, spilling from stack storage to heap first if full.
fast_put_byte :: #force_inline proc(f: ^Fast_Out, c: u8) #no_bounds_check {
	if f.on_stack {
		if f.out.cursor < f.out.size {
			f.out.buf[f.out.cursor] = c
			f.out.cursor += 1
			return
		}
		if !fast_spill_to_heap(f, 1) {
			return
		}
	}
	put_byte(&f.out, c)
}

// Finalizes `f`: clears `f.oom_scratch`, drops storage and returns `err` when non-nil, else in stack mode
// copies written bytes into an exact allocation from `f.out.allocator`, or delegates to `out_finish`.
@(require_results)
fast_finish :: #force_inline proc(f: ^Fast_Out, err: Error = nil) -> (text: []u8, out_err: Error) #no_bounds_check {
	f.oom_scratch = nil
	if intrinsics.expect(err != nil, false) {
		fast_drop(f)
		return nil, err
	}
	if f.on_stack {
		if intrinsics.expect(f.out.err != nil, false) {
			return nil, f.out.err
		}
		n := f.out.cursor
		if n == 0 {
			return nil, nil
		}
		raw, aerr := tape.alloc_exact(n, 1, f.out.allocator)
		if aerr != nil {
			return nil, aerr
		}
		intrinsics.mem_copy_non_overlapping(raw_data(raw), f.stack_buf, n)
		return raw, nil
	}
	return out_finish(&f.out)
}

// Returns `(buf, p, limit)` for `f` with `>= slop` bytes writable ahead of `p` whenever `uintptr(p) <= uintptr(limit)`.
@(require_results)
fast_buf_state :: #force_inline proc "contextless" (f: ^Fast_Out, slop: int) -> (buf, p, limit: [^]u8) #no_bounds_check {
	out := &f.out
	if intrinsics.expect(out.err != nil || out.buf == nil, false) {
		s := f.oom_scratch
		return s, s, s
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
}

// Writes `ptr_sub(p, buf)` back to `f.out.cursor` unless a sticky error is already recorded.
fast_sync_cursor :: #force_inline proc "contextless" (f: ^Fast_Out, buf, p: [^]u8) {
	if f.out.err == nil {
		f.out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
}

// Whether `f.out` has recorded a sticky allocator or sink I/O error.
@(require_results)
fast_has_err :: #force_inline proc "contextless" (f: ^Fast_Out) -> bool {
	return f.out.err != nil
}

// Spills stack-resident bytes in `f` to a heap `Out` with at least `need` free bytes past `cursor`.
@(cold, require_results)
fast_spill_to_heap :: #force_no_inline proc(f: ^Fast_Out, need: int) -> bool #no_bounds_check {
	if f.out.err != nil {
		f.out.cursor = 0
		return false
	}
	written := f.out.cursor
	if need > max(int) - written {
		f.out.err = runtime.Allocator_Error.Out_Of_Memory
		f.out.cursor = 0
		return false
	}
	target := max(written + need, ROOM_MAX)
	heap_out: Out
	if err := out_start(&heap_out, f.out.allocator, {}, target); err != nil {
		f.out.err = err
		f.out.cursor = 0
		return false
	}
	if written > 0 {
		intrinsics.mem_copy_non_overlapping(heap_out.buf, f.stack_buf, written)
	}
	heap_out.cursor = written
	f.out = heap_out
	f.on_stack = false
	return true
}

// Ensures `f` can absorb `need` bytes via `write.Out` helpers, spilling from stack storage when necessary.
@(require_results)
fast_ensure_heap :: #force_inline proc(f: ^Fast_Out, need: int) -> bool #no_bounds_check {
	if !f.on_stack {
		return true
	}
	avail := f.out.size - f.out.cursor
	if need <= avail {
		return true
	}
	return fast_spill_to_heap(f, max(need, ROOM_MAX))
}

// Syncs `p`, reserves at least `need` writable bytes (spilling stack storage if active), and returns refreshed `(buf, p, limit)`.
// On sticky error or OOM returns `(oom_scratch, oom_scratch, oom_scratch)`.
@(cold, require_results)
fast_grow :: #force_no_inline proc(f: ^Fast_Out, buf, p: [^]u8, need, slop: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if intrinsics.expect(f.out.err != nil, false) {
		s := f.oom_scratch
		return s, s, s
	}
	f.out.cursor = int(intrinsics.ptr_sub(p, buf))
	want := max(need, slop)
	if f.on_stack {
		if !fast_spill_to_heap(f, want) {
			s := f.oom_scratch
			return s, s, s
		}
		out := &f.out
		return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):]
	}
	out := &f.out
	q: [^]u8
	if intrinsics.expect(want <= ROOM_MAX, true) {
		q = room(out, want)
	} else if out.size - out.cursor >= want {
		q = out.buf[out.cursor:]
	} else if out.sink.procedure == nil {
		if grow_buf(out, want) {
			q = out.buf[out.cursor:]
		}
	} else if want <= SINK_BYTES {
		drain(out)
		q = out.buf
	} else {
		out.err = .Out_Of_Memory
		out.cursor = 0
	}
	if intrinsics.expect(q == nil || out.err != nil, false) {
		s := f.oom_scratch
		return s, s, s
	}
	return out.buf, q, out.buf[max(out.size - slop, 0):]
}

// Refreshes `(buf, p, limit, false)` after a refused sync write, avoiding stale pointers if `out.buf` moved or cleared.
@(require_results)
fast_resync_fail :: #force_inline proc "contextless" (f: ^Fast_Out) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &f.out
	if intrinsics.expect(out.buf == nil, false) {
		sc := f.oom_scratch
		return sc, sc, sc, false
	}
	return out.buf, out.buf[out.cursor:], out.buf, false
}

// Refreshes `(buf, p, limit, true)` after a sync write, reserving `slop` bytes when not on stack.
@(require_results)
fast_resync_room :: #force_inline proc(f: ^Fast_Out, slop: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	out := &f.out
	if !f.on_stack && out.size - out.cursor < slop {
		if out.err == nil {
			_ = room(out, slop)
		}
		if intrinsics.expect(out.buf == nil || out.err != nil, false) {
			sc := f.oom_scratch
			return sc, sc, sc, true
		}
	}
	if intrinsics.expect(out.buf == nil, false) {
		sc := f.oom_scratch
		return sc, sc, sc, true
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - slop, 0):], true
}

// Shared inline-or-dynamic slice growth helper for stack-first prep buffers (`cbor`, `toml`).
@(require_results)
inline_buf_grow :: proc(inline_buf: []$T, dyn: ^[dynamic]T, cur_len, need: int) -> ([]T, runtime.Allocator_Error) #no_bounds_check {
	using_dyn := cap(dyn^) > 0
	if !using_dyn && need <= len(inline_buf) {
		return inline_buf, nil
	}
	if dyn.allocator.procedure == nil {
		return nil, .Out_Of_Memory
	}
	when size_of(T) > 0 {
		if need > max(int) / size_of(T) {
			return nil, .Out_Of_Memory
		}
	}
	if !using_dyn || len(dyn^) < need {
		base := len(dyn^) if using_dyn else len(inline_buf)
		hi := max(need, base)
		max_elems := max(int) / size_of(T) when size_of(T) > 0 else max(int)
		target := hi * 2 if hi <= max_elems / 2 else max(need, base)
		if err := non_zero_resize(dyn, target); err != nil || len(dyn^) < target || raw_data(dyn^) == nil {
			return nil, err if err != nil else .Out_Of_Memory
		}
		if !using_dyn && cur_len > 0 {
			intrinsics.mem_copy_non_overlapping(raw_data(dyn^), raw_data(inline_buf), cur_len * size_of(T))
		}
	}
	return dyn[:], nil
}

@(private = "file")
FAST_NULL_LIT :: u32le('n') | u32le('u') << 8 | u32le('l') << 16 | u32le('l') << 24
@(private = "file")
FAST_TRUE_LIT :: u32le('t') | u32le('r') << 8 | u32le('u') << 16 | u32le('e') << 24
@(private = "file")
FAST_FALSE_LIT :: u64le('f') | u64le('a') << 8 | u64le('l') << 16 | u64le('s') << 24 | u64le('e') << 32

// Writes `"null"` inline at `p`. Invariant: caller guarantees >= 4 writable bytes at `p`.
fast_put_null :: #force_inline proc "contextless" (p: [^]u8) -> [^]u8 #no_bounds_check {
	intrinsics.unaligned_store((^u32le)(p), FAST_NULL_LIT)
	return p[4:]
}

// Writes `"true"` or `"false"` inline at `p`. Invariant: caller guarantees >= 8 writable bytes at `p`.
fast_put_bool :: #force_inline proc "contextless" (p: [^]u8, b: bool) -> [^]u8 #no_bounds_check {
	if b {
		intrinsics.unaligned_store((^u32le)(p), FAST_TRUE_LIT)
		return p[4:]
	}
	intrinsics.unaligned_store((^u64le)(p), FAST_FALSE_LIT)
	return p[5:]
}

// Writes decimal `v` inline at `p`. Invariant: caller guarantees >= 24 writable bytes at `p`.
fast_put_i64 :: #force_inline proc "contextless" (p: [^]u8, v: i64) -> [^]u8 #no_bounds_check {
	return p[spell.put_i64(p, v):]
}

// Writes decimal `v` inline at `p`. Invariant: caller guarantees >= 24 writable bytes at `p`.
fast_put_u64 :: #force_inline proc "contextless" (p: [^]u8, v: u64) -> [^]u8 #no_bounds_check {
	return p[spell.put_u64(p, v):]
}

// Writes shortest finite decimal `f` inline at `p`; returns `ok = false` on non-finite values.
// Invariant: caller guarantees >= 32 writable bytes at `p`.
fast_put_f64 :: #force_inline proc "contextless" (p: [^]u8, f: f64) -> ([^]u8, bool) #no_bounds_check {
	n, ok := spell.put_f64(p, f)
	return p[n:], ok
}

// No-op container-close callback for binary `marshal_direct` / `dump_direct_raw` emitters without closing delimiters.
fast_noop_close :: #force_inline proc(f: ^Fast_Out, buf, p, limit: [^]u8, is_obj: bool, aux: u32, depth: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	_, _, _, _ = f, is_obj, aux, depth
	return buf, p, limit
}

// No-op separator callback for binary `marshal_direct` / `dump_direct_raw` emitters without element separators.
fast_noop_sep :: #force_inline proc(f: ^Fast_Out, buf, p, limit: [^]u8, aux: ^u32, depth: int) -> ([^]u8, [^]u8, [^]u8, bool) #no_bounds_check {
	_, _, _ = f, aux, depth
	return buf, p, limit, false
}

// Writable bytes guaranteed ahead of `p` on register-hoisted `(buf, p, limit)` text writers (`toml`, `hcl`, `ini`, `dotenv`).
FAST_WRITE_SLOP :: 512
#assert(FAST_WRITE_SLOP <= ROOM_MAX)

fast_buf_reload :: #force_inline proc "contextless" (out: ^Out, oom: [^]u8) -> (buf, p, limit: [^]u8) #no_bounds_check {
	if intrinsics.expect(out.err != nil || out.buf == nil, false) {
		return oom, oom, oom
	}
	return out.buf, out.buf[out.cursor:], out.buf[max(out.size - FAST_WRITE_SLOP, 0):]
}

fast_buf_grow :: #force_no_inline proc(out: ^Out, oom, buf, p: [^]u8, need: int) -> ([^]u8, [^]u8, [^]u8) #no_bounds_check {
	if intrinsics.expect(out.err != nil, false) {
		return oom, oom, oom
	}
	out.cursor = int(intrinsics.ptr_sub(p, buf))
	q := room(out, need)
	if intrinsics.expect(q == nil, false) {
		return oom, oom, oom
	}
	return out.buf, q, out.buf[max(out.size - FAST_WRITE_SLOP, 0):]
}

fast_buf_sync :: #force_inline proc "contextless" (out: ^Out, buf, p: [^]u8) {
	if out.err == nil {
		out.cursor = int(intrinsics.ptr_sub(p, buf))
	}
}
