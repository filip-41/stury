package query

import "base:runtime"
import "stury:lib/core/tape"

// Heap block allocator, budget-counted `runtime.Allocator`, and iterative detachment from borrowed documents.

// The block sizes the heap keeps free lists of: 16-byte steps to 256, then doubling to 64 KiB.
@(private = "file", rodata)
CLASS_SIZES := [?]u32{
	16, 32, 48, 64, 80, 96, 112, 128, 144, 160, 176, 192, 208, 224, 240, 256,
	512, 1024, 2048, 4096, 8192, 16384, 32768, 65536,
}
@(private)
DIRECT :: u8(0xFF)

// Where a run's values live: its allocator, the free lists of its block sizes, the bytes it holds against its memory
// budget, and the error the last failed operation set. One thread uses a heap at a time.
Heap :: struct {
	allocator:       runtime.Allocator,
	free:            [len(CLASS_SIZES)]rawptr,
	used:            u64, // bytes taken from `allocator`, free-listed ones included
	limit:           u64, // 0 for none
	err:             Error,
	dying:           ^Block, // containers whose children `free_tree` has yet to give up
	slabs:           ^Slab, // the memory the free lists' blocks are cut from, freed with the heap
	cut:             [len(CLASS_SIZES)]u8, // how many slabs of each size class the heap has cut, which sizes the next
	// The deepest level, the outermost value's being 0, an operation goes down to in a value or a path: 0 for
	// `tape.DEFAULT_DEPTH`.
	depth:           int,
	// A read reached a value a partial document did not keep, which it read as absent.
	tainted:         bool,
	// When true, document scalar reads detach plain values instead of retaining `Doc_Block` for provenance/facts.
	detach_scalars:  bool,
	// Optional hook backing writes to fact paths.
	write_fact:      Fact_Writer,
	write_fact_data: rawptr,
	// Keyed hash seed (`0` = deterministic default; non-zero mixes per-run entropy against HashDoS).
	seed:            u64,
}

// What an operation gives beside its value: `.Error` with the error in `Heap.err`.
Status :: enum u8 {
	Ok,
	Error,
}

heap_init :: proc(h: ^Heap, allocator: runtime.Allocator, memory_limit: u64 = 0, depth := 0, seed: u64 = 0) {
	h^ = {allocator = allocator, limit = memory_limit, depth = depth, seed = seed}
}

// The deepest level an operation of heap `h` goes down to.
depth_limit :: #force_inline proc "contextless" (h: ^Heap) -> int {
	return h.depth if h.depth > 0 else tape.DEFAULT_DEPTH
}

// Frees the heap's blocks and the error. Values still held lose their blocks, so the caller releases them first.
heap_destroy :: proc(h: ^Heap) {
	clear_error(h)
	for s := h.slabs; s != nil; {
		next := s.next
		runtime.mem_free_with_size(s, s.size, h.allocator)
		s = next
	}
	h.slabs = nil
	h.free = {}
	h.cut = {}
	h.used = 0
}

// A run of blocks of one size class, taken from the allocator at once, with this header before them.
@(private = "file")
Slab :: struct {
	next: ^Slab,
	size: int,
}

// The slab's blocks start past its header at 16 bytes, their alignment.
@(private = "file")
SLAB_HEAD :: 16

#assert(size_of(Slab) <= SLAB_HEAD)

// The blocks a class's first slab holds: each later slab of the class holds twice the last, up to `SLAB_BYTES`.
@(private = "file")
SLAB_FIRST :: 4
@(private = "file")
SLAB_BYTES :: 256 * 1024

// Cuts a slab of class `class`'s blocks of `room` bytes, gives the first and free-lists the rest.
@(private = "file", cold)
cut_slab :: proc(h: ^Heap, class: u8, room: int) -> (res: ^Block, status: Status) #no_bounds_check {
	count := max(1, min(SLAB_FIRST << h.cut[class], SLAB_BYTES / room))
	if h.limit != 0 && h.used + u64(room) > h.limit {
		return nil, fail_memory(h)
	}
	if h.limit != 0 {
		count = max(1, min(count, int((h.limit - h.used) / u64(room))))
	}
	size := SLAB_HEAD + count * room
	mem, err := runtime.mem_alloc_non_zeroed(size, 16, h.allocator)
	if err != nil {
		return nil, fail_memory(h)
	}
	s := (^Slab)(raw_data(mem))
	s^ = {next = h.slabs, size = size}
	h.slabs = s
	h.cut[class] = min(h.cut[class] + 1, 15)
	h.used += u64(count * room)
	first := uintptr(s) + SLAB_HEAD
	for i := count - 1; i >= 1; i -= 1 {
		at := rawptr(first + uintptr(i * room))
		(^rawptr)(at)^ = h.free[class]
		h.free[class] = at
	}
	b := (^Block)(first)
	b^ = {rc = 1, class = class}
	return b, .Ok
}

// Direct block `b` of `size` bytes grown to `to` bytes, moved if the allocator has to, its contents kept.
@(private)
resize_direct :: proc(h: ^Heap, b: ^Block, size, to: int) -> (res: ^Block, status: Status) {
	if h.limit != 0 && h.used + u64(to - size) > h.limit {
		return nil, fail_memory(h)
	}
	mem, err := runtime.mem_resize(b, size, to, 16, h.allocator)
	if err != nil {
		return nil, fail_memory(h)
	}
	h.used += u64(to - size)
	return (^Block)(raw_data(mem)), .Ok
}

// A block of at least `size` bytes, its header's count 1, or `.Error` with `.Memory` set.
@(require_results)
alloc_block :: proc(h: ^Heap, size: int) -> (res: ^Block, status: Status) #no_bounds_check {
	class := size_class(size)
	if class != DIRECT {
		if head := h.free[class]; head != nil {
			h.free[class] = (^rawptr)(head)^
			b := (^Block)(head)
			b^ = {rc = 1, class = class}
			return b, .Ok
		}
		return cut_slab(h, class, int(CLASS_SIZES[class]))
	}
	room := size
	if h.limit != 0 && h.used + u64(room) > h.limit {
		return nil, fail_memory(h)
	}
	mem, err := runtime.mem_alloc_non_zeroed(room, 16, h.allocator)
	if err != nil {
		return nil, fail_memory(h)
	}
	h.used += u64(room)
	b := (^Block)(raw_data(mem))
	b^ = {rc = 1, class = class}
	return b, .Ok
}

// An allocator over the heap's own that counts what it holds against the memory budget, for memory a run keeps beside
// its values. Each allocation sits after a header that holds its size and where its own block starts, so a free needs
// nothing from the caller.
heap_allocator :: proc "contextless" (h: ^Heap) -> runtime.Allocator {
	return {procedure = counted_proc, data = h}
}

@(private = "file")
Counted_Header :: struct {
	room:  int, // the bytes taken from the heap's allocator, the header's padding included
	start: int, // the bytes from the block's start to the allocation
}

@(private = "file")
counted_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_ptr: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	runtime.Allocator_Error,
) {
	h := (^Heap)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		start := max(alignment, size_of(Counted_Header))
		room := size + start
		if h.limit != 0 && h.used + u64(room) > h.limit {
			return nil, .Out_Of_Memory
		}
		raw: []byte
		err: runtime.Allocator_Error
		if mode == .Alloc {
			raw, err = runtime.mem_alloc(room, start, h.allocator, loc)
		} else {
			raw, err = runtime.mem_alloc_non_zeroed(room, start, h.allocator, loc)
		}
		if err != nil {
			return nil, err
		}
		(^Counted_Header)(raw_data(raw)[start - size_of(Counted_Header):])^ = {room, start}
		h.used += u64(room)
		return raw[start:][:size], nil
	case .Free:
		if old_ptr == nil {
			return nil, nil
		}
		head := (^Counted_Header)(uintptr(old_ptr) - size_of(Counted_Header))^
		h.used -= u64(head.room)
		runtime.mem_free_with_size(rawptr(uintptr(old_ptr) - uintptr(head.start)), head.room, h.allocator, loc)
		return nil, nil
	case .Resize, .Resize_Non_Zeroed:
		if old_ptr == nil {
			return counted_proc(data, .Alloc if mode == .Resize else .Alloc_Non_Zeroed, size, alignment, nil, 0, loc)
		}
		grown, err := counted_proc(data, .Alloc_Non_Zeroed, size, alignment, nil, 0, loc)
		if err != nil {
			return nil, err
		}
		copy(grown, ([^]byte)(old_ptr)[:min(old_size, size)])
		if mode == .Resize && size > old_size {
			runtime.mem_zero(raw_data(grown)[old_size:], size - old_size)
		}
		_, _ = counted_proc(data, .Free, 0, 0, old_ptr, old_size, loc)
		return grown, nil
	case .Free_All, .Query_Info:
		return nil, .Mode_Not_Implemented
	case .Query_Features:
		set := (^runtime.Allocator_Mode_Set)(old_ptr)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features}
		}
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

// The bytes a block of `size` takes, past which it is moved to grow.
@(private)
block_room :: #force_inline proc "contextless" (size: int) -> int {
	class := size_class(size)
	return int(CLASS_SIZES[class]) if class != DIRECT else size
}

@(private = "file")
size_class :: #force_inline proc "contextless" (size: int) -> u8 {
	if size <= 256 {
		return u8(max(size - 1, 0) >> 4)
	}
	if size > 65536 {
		return DIRECT
	}
	c := u8(16)
	for s := 512; s < size; s <<= 1 {
		c += 1
	}
	return c
}

// Gives back block `b` of `size` bytes, which a caller made with `alloc_block` and holds no value in.
give_back :: proc(h: ^Heap, b: ^Block, size: int) {
	free_block(h, b, block_room(size))
}

// Gives back a block whose count reached 0, its children already given up. `size` is its size for a direct one.
@(private)
free_block :: proc(h: ^Heap, b: ^Block, size: int) #no_bounds_check {
	if class := b.class; class != DIRECT {
		(^rawptr)(b)^ = h.free[class]
		h.free[class] = b
		return
	}
	h.used -= u64(size)
	runtime.mem_free_with_size(b, size, h.allocator)
}

// The bytes of the heap's blocks in use: what it took from its allocator, but its free lists.
heap_live :: proc(h: ^Heap) -> u64 {
	free: u64
	for head, class in h.free {
		for b := head; b != nil; b = (^rawptr)(b)^ {
			free += u64(CLASS_SIZES[class])
		}
	}
	return h.used - free
}

// Returns an owned `Value` detached from any unowned (`owned == false`) `Doc_Block` so it can safely
// outlive a caller's temporary `tape.Document` (e.g., across streaming pipeline batches).
// When `v` holds no unowned document references, returns `retain(v)` without allocating.
// Uses explicit heap stacks.
@(require_results)
detach_borrowed :: proc(h: ^Heap, v: Value) -> (out: Value, status: Status) {
	if h == nil {
		return ABSENT, .Error
	}
	limit := depth_limit(h)
	has_borrowed, too_deep := value_has_borrowed_doc(h, v, limit) or_return
	if too_deep {
		return ABSENT, fail(h, .Depth, .None)
	}
	if !has_borrowed {
		return retain(v), .Ok
	}
	return detach_borrowed_walk(h, v, limit)
}

@(private = "file")
scalar_is_borrowed :: #force_inline proc "contextless" (v: Value) -> bool {
	#partial switch v.kind {
	case .Node:
		return !(^Doc_Block)(v.p).owned
	case .Overlay:
		ob := (^Overlay_Block)(block_of(v))
		if ob == nil || ob.doc_block == nil || !ob.doc_block.owned {
			return true
		}
		k := type_of(v)
		return k == .Array || k == .Object
	case .String, .Bytes:
		if !v.held {
			return false
		}
		sb := (^Str_Block)(block_of(v))
		return sb.flags & BLOCK_HAS_ORIGIN != 0 && !str_doc_slot(sb)^.owned
	}
	return false
}

// Iterative scan checking whether `v` contains any unowned `Doc_Block` or `Overlay` reference.
@(private = "file")
value_has_borrowed_doc :: proc(h: ^Heap, v: Value, limit: int) -> (has_borrowed, too_deep: bool, status: Status) {
	if v.kind != .Array && v.kind != .Object {
		return scalar_is_borrowed(v), false, .Ok
	}
	if block_of(v) == nil || block_of(v).flags & BLOCK_HAS_HELD == 0 {
		return false, false, .Ok
	}
	Scan_Frame :: struct {
		v: Value,
		i: int,
	}
	st: Small_Stack(Scan_Frame, 16)
	defer delete(st.dyn)
	small_stack_push(h, &st, Scan_Frame{v = v}) or_return
	for small_stack_len(&st) > 0 {
		f := small_stack_top(&st)
		if f.v.kind == .Array {
			items := items_of(f.v)
			if f.i >= len(items) {
				small_stack_pop(&st)
				continue
			}
			child := items[f.i]
			f.i += 1
			if child.kind == .Array || child.kind == .Object {
				if b := block_of(child); b != nil && b.flags & BLOCK_HAS_HELD != 0 {
					if small_stack_len(&st) > limit {
						return true, true, .Ok
					}
					small_stack_push(h, &st, Scan_Frame{v = child}) or_return
				}
			} else if scalar_is_borrowed(child) {
				return true, false, .Ok
			}
		} else {
			entries := entries_of(f.v)
			if f.i >= len(entries) {
				small_stack_pop(&st)
				continue
			}
			e := entries[f.i]
			f.i += 1
			if scalar_is_borrowed(e.key) {
				return true, false, .Ok
			}
			if e.value.kind == .Array || e.value.kind == .Object {
				if b := block_of(e.value); b != nil && b.flags & BLOCK_HAS_HELD != 0 {
					if small_stack_len(&st) > limit {
						return true, true, .Ok
					}
					small_stack_push(h, &st, Scan_Frame{v = e.value}) or_return
				}
			} else if scalar_is_borrowed(e.value) {
				return true, false, .Ok
			}
		}
	}
	return false, false, .Ok
}

@(private = "file")
detach_scalar :: proc(h: ^Heap, v: Value) -> (Value, Status) {
	if !scalar_is_borrowed(v) {
		return retain(v), .Ok
	}
	#partial switch type_of(v) {
	case .Absent: return ABSENT, .Ok
	case .Null:   return NULL, .Ok
	case .False:  return FALSE, .Ok
	case .True:   return TRUE, .Ok
	case .Number: return number_of(h, v)
	case .String:
		s := text_of(v)
		dk := tape.Date_Kind.None
		if d, at, ok := value_origin_doc(v); ok && d != nil {
			dk = tape.date_kind(d, at)
		}
		if dk == .None && v.kind == .Overlay {
			prev_tainted := h.tainted
			tv, st := fact_read(h, v, .Tag)
			if st == .Ok {
				if is_text(tv) {
					tag := text_of(tv)
					for k in tape.Date_Kind.Datetime ..= tape.Date_Kind.Local_Time {
						if tag == tape.DATE_NAMES[k] {
							dk = k
							break
						}
					}
				}
				release(h, tv)
			} else {
				clear_error(h)
				if !prev_tainted { h.tainted = false }
			}
		}
		if dk != .None {
			return date_tagged_value(h, s, dk)
		}
		return text_value(h, s)
	case .Bytes:  return bytes_value(h, bytes_of(v))
	}
	return NULL, .Ok
}

// Iterative deep detachment of any container holding borrowed document references (explicit stack).
@(private = "file")
detach_borrowed_walk :: proc(h: ^Heap, root: Value, limit: int) -> (out: Value, status: Status) {
	t := type_of(root)
	if t != .Array && t != .Object {
		return detach_scalar(h, root)
	}
	Frame :: struct {
		from, out, key: Value,
		c:              Cursor,
	}
	drop_f :: proc(h: ^Heap, f: ^Frame) {
		cursor_close(&f.c)
		release(h, f.out)
		release(h, f.key)
		release(h, f.from)
	}
	push_f :: proc(h: ^Heap, st: ^Small_Stack(Frame, 8), from, key: Value) -> Status {
		n := length_of(h, from)
		if h.tainted {
			release(h, from)
			release(h, key)
			return .Error
		}
		dst: Value
		s: Status
		if type_of(from) == .Array {
			dst, s = make_array(h, n)
		} else {
			dst, s = make_object(h, n)
		}
		c: Cursor
		if s == .Ok {
			c, s = cursor_open(h, from)
		}
		f := Frame{from = from, out = dst, key = key, c = c}
		if s != .Ok {
			drop_f(h, &f)
			return s
		}
		if ps := small_stack_push(h, st, f); ps != .Ok {
			drop_f(h, &f)
			return ps
		}
		return .Ok
	}
	put_into :: proc(h: ^Heap, f: ^Frame, k, val: Value) -> Status {
		return append_owned(h, &f.out, val) if f.out.kind == .Array else object_put(h, &f.out, k, val)
	}

	st: Small_Stack(Frame, 8)
	defer {
		for k in 0 ..< st.sp {
			drop_f(h, &st.buf[k])
		}
		for &f in st.dyn {
			drop_f(h, &f)
		}
		delete(st.dyn)
	}
	push_f(h, &st, retain(root), ABSENT) or_return
	for small_stack_len(&st) > 0 {
		f := small_stack_top(&st)
		k, x, more := cursor_next(h, &f.c) or_return
		if !more {
			release(h, k)
			done := f^
			small_stack_pop(&st)
			cursor_close(&done.c)
			release(h, done.from)
			if small_stack_len(&st) == 0 {
				return done.out, .Ok
			}
			put_into(h, small_stack_top(&st), done.key, done.out) or_return
			continue
		}
		if f.out.kind == .Object {
			dk, ks := detach_scalar(h, k)
			release(h, k)
			if ks != .Ok {
				release(h, x)
				return ABSENT, ks
			}
			k = dk
		} else {
			release(h, k)
		}
		if xt := type_of(x); xt == .Array || xt == .Object {
			if (x.kind == .Array || x.kind == .Object) && (block_of(x) == nil || block_of(x).flags & BLOCK_HAS_HELD == 0) {
				put_into(h, f, k, x) or_return
				continue
			}
			if small_stack_len(&st) > limit {
				release(h, k)
				release(h, x)
				return ABSENT, fail(h, .Depth, .None)
			}
			push_f(h, &st, x, k) or_return
			continue
		}
		dx, ds := detach_scalar(h, x)
		release(h, x)
		if ds != .Ok {
			release(h, k)
			return ABSENT, ds
		}
		put_into(h, f, k, dx) or_return
	}
	return ABSENT, .Ok
}

// Inline stack with dynamic spill for iterative traversals (`equal`, `hash`, `write_json`, `built_deep`, `detach_borrowed`).
// `buf` is indexed via multi-pointer so escape analysis does not track per-element paths through an embedded struct array.
@(private)
Small_Stack :: struct($T: typeid, $N: int) {
	buf: [N]T,
	sp:  int,
	dyn: [dynamic]T,
}

@(private)
small_stack_len :: #force_inline proc "contextless" (s: ^Small_Stack($T, $N)) -> int {
	return s.sp + len(s.dyn)
}

@(private)
small_stack_top :: #force_inline proc "contextless" (s: ^Small_Stack($T, $N)) -> ^T #no_bounds_check {
	return &s.dyn[len(s.dyn) - 1] if len(s.dyn) > 0 else &(([^]T)(rawptr(&s.buf))[s.sp - 1])
}

@(private)
small_stack_push :: #force_inline proc(h: ^Heap, s: ^Small_Stack($T, $N), item: T) -> Status #no_bounds_check {
	if len(s.dyn) == 0 && s.sp < N {
		([^]T)(rawptr(&s.buf))[s.sp] = item
		s.sp += 1
		return .Ok
	}
	if s.dyn.allocator.procedure == nil {
		dyn, derr := make([dynamic]T, 0, 2 * N, heap_allocator(h))
		if derr != nil {
			return fail_memory(h)
		}
		s.dyn = dyn
	}
	if _, err := append(&s.dyn, item); err != nil {
		return fail_memory(h)
	}
	return .Ok
}

@(private)
small_stack_pop :: #force_inline proc(s: ^Small_Stack($T, $N)) {
	if len(s.dyn) > 0 {
		pop(&s.dyn)
	} else {
		s.sp -= 1
	}
}
