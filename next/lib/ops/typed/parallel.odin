package typed

import "base:intrinsics"
import "base:runtime"
import "core:sync"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Parallel typed unmarshal for large root or nested spine lists (`.Slice` / `.Dynamic`).
//
// Read scratch (frames, `before`, `held`, `zero`, `seen` wide words, `first_met` sets, `Refusing_Reader` tables, and
// worker temporary element buffers) never lives in worker result blocks. Any chunk fault, type refusal, or refused
// allocation discards worker outputs, restores `target`, and falls back to the serial read so results always equal
// serial.

// Maximum parts per parallel typed read (kept on the stack; coupled to `tape.MAX_RECORD_CHUNKS`).
MAX_PARALLEL_PARTS :: tape.MAX_RECORD_CHUNKS

// Stack capacity for still-open parent containers when resuming a serial suffix after a parallel spine list.
@(private = "file")
SPINE_OPENS :: 64

// Initial, doubling-floor, and cap sizes for per-worker bump blocks in `.Blocks` mode.
@(private = "file")
BLOCK_MIN :: 4 << 10
@(private = "file")
BLOCK_INIT :: 64 << 10
@(private = "file")
BLOCK_MAX :: 4 << 20

@(private = "file")
SINGLE_THREADED_WASM :: (ODIN_ARCH == .wasm32 || ODIN_ARCH == .wasm64p32) && !intrinsics.has_target_feature("atomics")

// How parallel workers allocate persistent result data from `caller`:
// - `.Serial`: unknown, tracking, stack, scratch, freestanding/wasm heap, or heap under `Budget.memory != 0` — falls
//   back to serial with zero data races.
// - `.Blocks`: `.Free_All` without `.Free` (growing arenas, temp allocator) — per-worker doubling bump blocks under
//   `Block_Pool.lock`; frees on repeats are no-ops. Callers passing a tightly bounded fixed `mem.Arena` should either
//   set `opts.budget.memory` or omit `opts.runner`.
// - `.Direct`: thread-safe runtime heap (`hook.is_thread_safe_heap`) with `Budget.memory == 0` — workers call `caller`
//   directly (exact 1 allocation per string/list as serial).
Alloc_Class :: enum u8 {
	Serial,
	Blocks,
	Direct,
}

// Classifies `caller` under `opts` via `.Query_Features` and `hook.is_thread_safe_heap`.
@(require_results)
parallel_alloc_class :: proc(caller: runtime.Allocator, opts: tape.Options) -> Alloc_Class {
	if caller.procedure == nil {
		return .Serial
	}
	features: runtime.Allocator_Mode_Set
	_, err := caller.procedure(caller.data, .Query_Features, 0, 0, &features, 0)
	if err == nil && .Free_All in features && .Free not_in features {
		// Under a tight memory budget smaller than two init blocks, stay serial so speculative worker blocks cannot
		// prematurely exhaust the budget before a serial retry.
		if opts.budget.memory != 0 && opts.budget.memory < BLOCK_INIT * 2 {
			return .Serial
		}
		return .Blocks
	}
	if hook.is_thread_safe_heap(caller) && opts.budget.memory == 0 {
		return .Direct
	}
	return .Serial
}

// Target list discovered by the serial prefix probe (or constructed for root-list formats in `read_parallel_list`).
Parallel_List :: struct {
	owner: ^Record, // `.Slice` or `.Dynamic` record
	dest:  uintptr, // address of the target slice or dynamic array
	depth: int,     // container depth of the open list (1 for root array, >1 for nested spine)
	open:  u64,     // byte offset right after the array opener
}

// One chunk of elements of a parallel list.
Parallel_Part :: struct {
	from, to: int,
}

// Wrapper hook for the serial prefix walk that stops immediately upon opening a `.Slice` or `.Dynamic` target with a
// large remaining tail. `inner` sits at offset 0 so all fields (`expected`, `protocol`, `reader`) are inherited.
Probe_Reader :: struct($H: typeid) {
	using inner: H,
	found:       Parallel_List,
	min_tail:    u64,
	max_depth:   int,
}

#assert(offset_of(Probe_Reader(Text_Reader), inner) == 0)
#assert(offset_of(Probe_Reader(Refusing_Reader), inner) == 0)

// Prefix probe hook wrapping `text_hook` or `refusing_hook`.
probe_hook :: #force_inline proc "contextless" (h: ^Probe_Reader($H), s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) {
	when H == Refusing_Reader {
		r, a := refusing_hook(&h.inner, s, t, number)
		if t.kind == .Array && t.role == .Value && a == .Next && !h.done && h.passing == 0 && !h.value && probe_hit(h, t) {
			return r, .Stop
		}
		return r, a
	} else {
		r, a := text_hook(&h.inner, s, t, number)
		if t.kind == .Array && t.role == .Value && a == .Next && probe_hit(h, t) {
			return r, .Stop
		}
		return r, a
	}
}

@(private = "file")
probe_hit :: #force_inline proc "contextless" (h: ^Probe_Reader($H), t: tape.Token) -> bool {
	if .Dead in h.flags || h.sp < 2 || h.sp > h.max_depth {
		return false
	}
	after := t.lo + u64(t.n)
	if after >= h.len || h.len - after < h.min_tail {
		return false
	}
	f := &h.frames[h.sp - 1]
	owner := frame_owner(f)
	if owner.kind != .Slice && owner.kind != .Dynamic {
		return false
	}
	h.found = {owner = owner, dest = list_dest(f, owner), depth = h.sp - 1, open = after}
	return true
}

// Shared pool backing per-worker bump blocks in `.Blocks` mode, and shared lock for `opts.scratch` / `Budget.memory`.
@(private = "file")
Block_Pool :: struct {
	lock:    sync.Mutex,
	backing: runtime.Allocator,
	limit:   u64,
	held:    u64,
	refused: bool,
}

@(private = "file")
pool_alloc_locked :: proc(pool: ^Block_Pool, size, align: int) -> ([]u8, runtime.Allocator_Error) {
	if size <= 0 || pool.backing.procedure == nil {
		return nil, .Out_Of_Memory if size > 0 else nil
	}
	when !SINGLE_THREADED_WASM {
		sync.mutex_guard(&pool.lock)
	}
	size_u := u64(size)
	if pool.limit != 0 && size_u > pool.limit - min(pool.held, pool.limit) {
		pool.refused = true
		return nil, .Out_Of_Memory
	}
	data, err := runtime.mem_alloc_non_zeroed(size, align, pool.backing)
	if err != nil {
		return nil, err
	}
	pool.held += size_u
	return data, nil
}

// Per-worker bump-block allocator for `.Blocks` mode. Frees are no-ops; refills double from `next` under `pool.lock`.
@(private = "file")
Worker_Block :: struct {
	using bump: tape.Bump_Block,
	pool:       ^Block_Pool,
	next:       int,
}

@(private = "file")
worker_block_allocator :: proc "contextless" (b: ^Worker_Block) -> runtime.Allocator {
	return tape.bump_allocator(b, worker_block_grow)
}

@(private = "file", cold)
worker_block_grow :: proc(b: ^Worker_Block, size, align: int) -> ([]u8, runtime.Allocator_Error) {
	grow := max(b.next, size)
	data, err := pool_alloc_locked(b.pool, grow, max(align, 64))
	if err != nil || len(data) < size {
		return nil, err if err != nil else .Out_Of_Memory
	}
	b.next = min(max(b.next * 2, BLOCK_INIT), BLOCK_MAX)
	b.chunk, b.last, b.used = data, 0, size
	// Invariant: `tape.bump_take` guarantees `size > 0`, and `len(data) >= size` is checked above.
	#no_bounds_check return b.chunk[:size], nil
}

// Mutex-guarded scratch allocator sharing `pool.lock` (also counting against `pool.limit` when `pool.limit != 0`).
@(private = "file")
Locked_Scratch :: struct {
	backing: runtime.Allocator,
	pool:    ^Block_Pool,
}

@(private = "file")
locked_scratch_allocator :: proc "contextless" (s: ^Locked_Scratch) -> runtime.Allocator {
	return {locked_scratch_proc, s}
}

@(private = "file")
locked_scratch_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
	s := (^Locked_Scratch)(data)
	if s.backing.procedure == nil {
		return nil, nil
	}
	when !SINGLE_THREADED_WASM {
		sync.mutex_guard(&s.pool.lock)
	}
	size_u := u64(max(size, 0))
	old_u := u64(max(old_size, 0))
	if s.pool.limit != 0 {
		grows: u64
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			grows = size_u
		case .Resize, .Resize_Non_Zeroed:
			if size_u > old_u {
				grows = size_u - old_u
			}
		}
		if grows > 0 && grows > s.pool.limit - min(s.pool.held, s.pool.limit) {
			s.pool.refused = true
			return nil, .Out_Of_Memory
		}
	}
	block, err := s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {
		return block, err
	}
	if s.pool.limit != 0 {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			s.pool.held += size_u
		case .Resize, .Resize_Non_Zeroed:
			s.pool.held = s.pool.held - min(s.pool.held, old_u) + size_u
		case .Free:
			s.pool.held -= min(s.pool.held, old_u)
		case .Free_All:
			s.pool.held = 0
		}
	}
	return block, nil
}

// Per-worker output for one chunk of elements (kept compact to minimize calling-thread stack under `READ_STACK`).
@(private = "file")
Worker_Out :: struct {
	list:   runtime.Raw_Dynamic_Array,
	offset: int,
	failed: bool,
}

when size_of(uintptr) == 8 {
	#assert(size_of(Worker_Out) == 56)
}

// Outcome of walking one worker's part of a parallel list.
Part_Result :: struct {
	err:    tape.Error,
	astray: bool,
}

@(private = "file")
parallel_common_ready :: proc(target: rawptr, format: ^tape.Format, opts: tape.Options, caller: runtime.Allocator) -> (dups: tape.Duplicates, class: Alloc_Class, ok: bool) {
	if target == nil || opts.runner == nil || opts.runner.threads <= 0 || opts.pieces != nil || opts.budget.steps != 0 || tape.options_refused(format, opts) != nil {
		return
	}
	dups = format.dups if opts.dups == .Default else opts.dups
	if dups == .All || dups == .Group {
		return
	}
	class = parallel_alloc_class(caller, opts)
	ok = class != .Serial
	return
}

// Shared precondition checks and plan resolution for `read_parallel_list` and `read_parallel_spine`.
@(private = "file")
parallel_prepare :: proc(
	target: rawptr,
	T: typeid,
	format: ^tape.Format,
	tag: string,
	opts: tape.Options,
	uopts: Unmarshal_Options,
	caller: runtime.Allocator,
	made_buf: ^Plan,
) -> (plan: ^Plan, dups: tape.Duplicates, class: Alloc_Class, made, ok: bool) {
	if dups, class, ok = parallel_common_ready(target, format, opts, caller); !ok {
		return
	}
	ok = false
	plan = uopts.plan
	if plan == nil {
		if perr := make_temp_plan(T, tag, caller, made_buf); perr != nil {
			return
		}
		plan = made_buf
		made = true
	} else if !plan_matches(plan, T, tag) {
		return
	}
	if uopts.path != nil {
		clear(uopts.path)
	}
	ok = true
	return
}

// Checks preconditions for `read_parallel_list`, verifying that `T` is a slice or dynamic array.
@(require_results)
parallel_list_ready :: proc(
	target: rawptr,
	T: typeid,
	format: ^tape.Format,
	tag: string,
	opts: tape.Options,
	uopts: Unmarshal_Options,
	caller: runtime.Allocator,
) -> bool {
	if _, _, ok := parallel_common_ready(target, format, opts, caller); !ok {
		return false
	}
	if uopts.plan != nil {
		if !plan_matches(uopts.plan, T, tag) {
			return false
		}
		root_rec := (^Record)(uintptr(uopts.plan.root) - size_of(Record))
		return root_rec.kind == .Slice || root_rec.kind == .Dynamic
	}
	ti := type_info_of(T)
	if ti == nil {
		return false
	}
	#partial switch _ in runtime.type_info_base(ti).variant {
	case ^runtime.Type_Info_Slice, ^runtime.Type_Info_Dynamic_Array:
		return true
	}
	return false
}

// Direct parallel typed read for a root list (DSV, CBOR, MessagePack). Returns false to fall back to serial.
@(require_results)
read_parallel_list :: proc(
	src: []u8,
	target: rawptr,
	T: typeid,
	format: ^tape.Format,
	rules: ^tape.Rules,
	tag: string,
	opts: tape.Options,
	uopts: Unmarshal_Options,
	caller: runtime.Allocator,
	parts: []Parallel_Part,
	$H: typeid,
	$walk_part: proc(k: int, p: Parallel_Part, h: ^H, regs: ^hook.Regs, data: rawptr) -> Part_Result,
	data: rawptr,
	initial_held := u64(0),
) -> (done: bool) {
	if len(parts) < 2 || len(parts) > MAX_PARALLEL_PARTS {
		return false
	}
	made_buf: Plan
	plan, dups, class, made, prep_ok := parallel_prepare(target, T, format, tag, opts, uopts, caller, &made_buf)
	if !prep_ok {
		return false
	}
	defer if made {
		destroy_temp_plan(plan)
	}
	root_rec := (^Record)(uintptr(plan.root) - size_of(Record))
	if root_rec.kind != .Slice && root_rec.kind != .Dynamic {
		return false
	}
	pool := Block_Pool{backing = caller, limit = opts.budget.memory, held = initial_held}
	list := Parallel_List{owner = root_rec, dest = uintptr(target), depth = 1}
	return parallel_list_workers(src, format, rules, plan, list, parts, dups, uopts, opts, caller, class, &pool, made, H, walk_part, data)
}

// Parallel typed read for formats with nested/non-spine list roots (JSON, JSONC, JSON5).
// Walks serially until opening a `.Slice`/`.Dynamic` target with a large remaining tail, splits that list into parts
// via `$split_list`, parses whole elements in parallel, gathers into the exact target slice, and walks the suffix
// serially via `$walk_suffix`. Any failure restores `target` cleanly and returns false so the caller reruns serially
// with exact error, path, and budget semantics.
@(require_results)
read_parallel_spine :: proc(
	src: []u8,
	target: rawptr,
	T: typeid,
	format: ^tape.Format,
	rules: ^tape.Rules,
	tag: string,
	opts: tape.Options,
	uopts: Unmarshal_Options,
	caller: runtime.Allocator,
	max_depth: int,
	$H: typeid,
	$walk_prefix: proc(src: []u8, opts: tape.Options, h: ^Probe_Reader(H), regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	$split_list: proc(src: []u8, found: Parallel_List, opts: tape.Options, parts: []Parallel_Part, scratch: runtime.Allocator, data: rawptr) -> (n_parts: int, list_close: int, ok: bool),
	$walk_part: proc(k: int, p: Parallel_Part, found: Parallel_List, h: ^H, regs: ^hook.Regs, data: rawptr) -> Part_Result,
	$walk_suffix: proc(src: []u8, list_close: int, opens: []tape.Kind, opts: tape.Options, h: ^H, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, data: rawptr) -> (u64, tape.Error, bool),
	data: rawptr,
) -> (done: bool) {
	if len(src) < tape.PARALLEL_FROM {
		return false
	}
	made_buf: Plan
	plan, dups, class, made, prep_ok := parallel_prepare(target, T, format, tag, opts, uopts, caller, &made_buf)
	if !prep_ok {
		return false
	}
	defer if made {
		destroy_temp_plan(plan)
	}
	pool := Block_Pool{backing = caller, limit = opts.budget.memory}
	scratch_backing := hook.scratch_backing(opts, caller)
	// In `.Direct` mode `caller` is the unbudgeted runtime heap, so rollback cannot OOM partway under tight `opts.scratch`.
	undo_scratch := caller if class == .Direct else scratch_backing
	lscratch := Locked_Scratch{backing = scratch_backing, pool = &pool}
	scratch := locked_scratch_allocator(&lscratch)
	prefix_block := Worker_Block{pool = &pool, last = -1, next = BLOCK_MIN}
	prefix_alloc := worker_block_allocator(&prefix_block) if class == .Blocks else caller
	frames: [FRAME_ROOM]Frame = ---
	flags := reader_flags(dups, uopts, made)
	ctx := context
	ctx.allocator = prefix_alloc
	probe: Probe_Reader(H)
	init_reader(&probe.inner, src, format, plan, flags, uopts.borrow_strings, uopts.path, target, prefix_alloc, caller, scratch, &ctx, frames[:])
	when H == Text_Reader {
		memo: hook.Expected_Memo = ---
		probe.expected = &memo
	}
	probe.min_tail = u64(tape.PARALLEL_FROM)
	probe.max_depth = min(max_depth, SPINE_OPENS + 2)
	frames[0] = {b = u64(uintptr(&DEAD_BLOCK[1])), seen = SEEN_TARGET}
	// Always snapshot `target` before the prefix walk so any parallel or suffix abort restores caller-filled targets cleanly.
	before_buf: [BEFORE_ROOM]u8 = ---
	if !snapshot_before(&probe.inner.reader, target, before_buf[:]) {
		return false
	}
	defer cleanup_reader(&probe.inner, len(before_buf))
	when H == Refusing_Reader {
		defer refusing_free(&probe.inner)
	}
	abort :: proc(h: ^Reader, regs: hook.Regs, target: rawptr, undo_scratch: runtime.Allocator, settle: bool) -> bool {
		if settle && .Dead not_in h.flags {
			settle_open(h, regs, h.sp)
		}
		undo_target(h, target, undo_scratch)
		return false
	}
	regs := hook.Regs{NO_LIMIT, u64(uintptr(plan.root)), u64(uintptr(target))}
	_, perr, _ := walk_prefix(src, opts, &probe, &regs, scratch, &probe.ctx)
	if probe.found.owner == nil {
		// No large list was opened: the prefix walk already read the entire text.
		when H == Refusing_Reader {
			perr = refusing_end(&probe.inner, perr, rules)
		}
		need_settle := perr != nil
		if perr == nil {
			perr = probe.err
		}
		if pool.refused || perr != nil {
			return abort(&probe.inner, regs, target, undo_scratch, need_settle)
		}
		return true
	}
	if perr != nil || probe.err != nil || .Dead in probe.flags {
		return abort(&probe.inner, regs, target, undo_scratch, true)
	}
	when H == Refusing_Reader {
		if probe.keys.repeat != hook.NO_REPEAT || probe.keys.refused != nil {
			return abort(&probe.inner, regs, target, undo_scratch, true)
		}
	}
	parts: [MAX_PARALLEL_PARTS]Parallel_Part
	n_parts, list_close, split_ok := split_list(src, probe.found, opts, parts[:], scratch, data)
	if !split_ok || n_parts < 2 {
		return abort(&probe.inner, regs, target, undo_scratch, true)
	}
	Spine_Part_Wrap :: struct {
		found: Parallel_List,
		data:  rawptr,
	}
	wrap_walk :: proc(k: int, p: Parallel_Part, h: ^H, regs: ^hook.Regs, wdata: rawptr) -> Part_Result {
		w := (^Spine_Part_Wrap)(wdata)
		return walk_part(k, p, w.found, h, regs, w.data)
	}
	wrap := Spine_Part_Wrap{found = probe.found, data = data}
	if !parallel_list_workers(src, format, rules, plan, probe.found, parts[:n_parts], dups, uopts, opts, caller, class, &pool, made, H, wrap_walk, &wrap) {
		return abort(&probe.inner, regs, target, undo_scratch, true)
	}
	// Close the list frame on the prefix reader and walk the suffix serially.
	probe.sp -= 1
	lf := &probe.frames[probe.sp]
	own := (^Record)(uintptr(lf.b) - size_of(Record))
	regs = {lf.a, lf.b, lf.c + u64(own.stride)}
	when H == Refusing_Reader {
		hook.open_keys_close(&probe.keys)
	}
	// Collect the container kinds of the still-open parent frames for the suffix walk.
	opens_buf: [SPINE_OPENS]tape.Kind
	n_opens := probe.sp - 1
	if n_opens > len(opens_buf) {
		return abort(&probe.inner, regs, target, undo_scratch, true)
	}
	for i in 0 ..< n_opens {
		owner := frame_owner(&probe.frames[i + 1])
		opens_buf[i] = .Object if (owner.kind == .Struct || owner.kind == .Required || owner.kind == .Map) else .Array
	}
	_, serr, _ := walk_suffix(src, list_close, opens_buf[:n_opens], opts, &probe.inner, &regs, scratch, &probe.ctx, data)
	when H == Refusing_Reader {
		serr = refusing_end(&probe.inner, serr, rules)
	}
	if serr == nil {
		serr = probe.err
	}
	if serr != nil || pool.refused {
		return abort(&probe.inner, regs, target, undo_scratch, true)
	}
	return true
}

// Parses `parts` in parallel into per-worker temporary lists, then gathers them into the exact target slice/dynamic
// array at `list.dest`. On any error/refusal/OOM, frees all worker allocations cleanly and returns false.
@(private = "file")
parallel_list_workers :: proc(
	src: []u8,
	format: ^tape.Format,
	rules: ^tape.Rules,
	plan: ^Plan,
	list: Parallel_List,
	parts: []Parallel_Part,
	dups: tape.Duplicates,
	uopts: Unmarshal_Options,
	opts: tape.Options,
	caller: runtime.Allocator,
	class: Alloc_Class,
	pool: ^Block_Pool,
	made: bool,
	$H: typeid,
	$walk_part: proc(k: int, p: Parallel_Part, h: ^H, regs: ^hook.Regs, data: rawptr) -> Part_Result,
	data: rawptr,
) -> bool {
	n_parts := len(parts)
	elem_meta := &plan.meta[list.owner.meta]
	elem_size := int(elem_meta.size)
	elem_align := max(int(elem_meta.align), 1)
	scratch_backing := hook.scratch_backing(opts, caller)
	lscratch := Locked_Scratch{backing = scratch_backing, pool = pool}
	// On hosted non-Wasm targets with no memory budget, both the default allocator and explicit `runtime.heap_allocator()`
	// are already thread-safe and need no mutex.
	unlocked_scratch := false
	if opts.budget.memory == 0 {
		unlocked_scratch = hook.is_thread_safe_heap(scratch_backing)
		when ODIN_OS != .Freestanding && ODIN_ARCH != .wasm32 && ODIN_ARCH != .wasm64p32 && !ODIN_DEFAULT_TO_NIL_ALLOCATOR && !ODIN_DEFAULT_TO_PANIC_ALLOCATOR {
			if scratch_backing.procedure == runtime.default_allocator_proc {
				unlocked_scratch = true
			}
		}
	}
	scratch := scratch_backing if unlocked_scratch else locked_scratch_allocator(&lscratch)
	outs: [MAX_PARALLEL_PARTS]Worker_Out = ---
	intrinsics.mem_zero(&outs[0], n_parts * size_of(Worker_Out))
	flags := reader_flags(dups, uopts, made) + {.Worker_List}
	Job :: struct {
		src:       []u8,
		format:    ^tape.Format,
		rules:     ^tape.Rules,
		plan:      ^Plan,
		list:      Parallel_List,
		parts:     []Parallel_Part,
		outs:      []Worker_Out,
		flags:     Reader_Flags,
		borrow:    bool,
		caller:    runtime.Allocator,
		scratch:   runtime.Allocator,
		class:     Alloc_Class,
		pool:      ^Block_Pool,
		data:      rawptr,
	}
	worker :: proc(arg: rawptr, k: int) {
		j := (^Job)(arg)
		p := j.parts[k]
		part_bytes := max(p.to - p.from, 0)
		// Start each worker's bump block at `clamp(part_bytes/4, BLOCK_MIN, BLOCK_INIT)` to avoid excess slack on small chunks.
		wblock := Worker_Block{
			pool = j.pool,
			last = -1,
			next = clamp(part_bytes / 4, BLOCK_MIN, BLOCK_INIT),
		}
		alloc := worker_block_allocator(&wblock) if j.class == .Blocks else j.caller
		frames: [FRAME_ROOM]Frame = ---
		ctx := context
		ctx.allocator = alloc
		hk_buf: [size_of(H) / size_of(u64)]u64 = ---
		#assert(size_of(hk_buf) == size_of(H))
		#assert(align_of(H) <= align_of(u64))
		hk := (^H)(&hk_buf[0])
		init_reader(hk, j.src, j.format, j.plan, j.flags, j.borrow, nil, nil, alloc, j.caller, j.scratch, &ctx, frames[:])
		when H == Text_Reader {
			memo: hook.Expected_Memo = ---
			hk.expected = &memo
		}
		// Copy the list record with kind `.Dynamic` so `publish_list` always records exact `cap` for scratch cleanup.
		worker_owner := j.list.owner^
		worker_owner.kind = .Dynamic
		// Frame 0: dead sentinel (without `SEEN_TARGET`, because all worker elements are fresh).
		// Frame 1: the parallel list frame (`POSITION_BLOCK` sentinel makes `list_dest` write to `j.outs[k].list`).
		frames[0] = {b = u64(uintptr(&DEAD_BLOCK[1]))}
		frames[1] = {
			a      = NO_LIMIT,
			b      = u64(uintptr(&POSITION_BLOCK[1])),
			c      = 0,
			seen   = 0,
			data   = nil,
			owner  = &worker_owner,
			target = uintptr(&j.outs[k].list),
		}
		hk.sp = 2
		regs := hook.Regs{0, u64(uintptr(worker_owner.first)), 0}
		res := walk_part(k, p, hk, &regs, j.data)
		err := res.err
		when H == Refusing_Reader {
			err = refusing_end(hk, err, j.rules)
		}
		if err == nil {
			err = hk.err
		}
		// Ensure the worker's list header is published into `j.outs[k].list` (handles both open non-final parts and
		// error paths cleanly).
		if hk.sp >= 2 && .Dead not_in hk.flags {
			settle_open(&hk.reader, regs, hk.sp)
		}
		cleanup_reader(&hk.reader, 0)
		j.outs[k].failed = err != nil || res.astray
	}
	job := Job {
		src     = src,
		format  = format,
		rules   = rules,
		plan    = plan,
		list    = list,
		parts   = parts,
		outs    = outs[:n_parts],
		flags   = flags,
		borrow  = uopts.borrow_strings,
		caller  = caller,
		scratch = scratch,
		class   = class,
		pool    = pool,
		data    = data,
	}
	tape.fan_each(opts.runner, n_parts, worker, &job)
	defer for k in 0 ..< n_parts {
		l := outs[k].list
		if l.data != nil {
			runtime.mem_free_with_size(l.data, l.cap * elem_size, scratch)
		}
	}
	ok := !pool.refused
	total := 0
	for k in 0 ..< n_parts {
		if outs[k].failed {
			ok = false
		}
		outs[k].offset = total
		if outs[k].list.len > max(int) - total {
			ok = false
		} else {
			total += outs[k].list.len
		}
	}
	need := 0
	final_data: rawptr
	final_bytes: []u8
	if ok && total > 0 && elem_size > 0 {
		if total > max(int) / elem_size {
			ok = false
		} else {
			need = total * elem_size
			aerr: runtime.Allocator_Error
			if class == .Blocks {
				final_bytes, aerr = pool_alloc_locked(pool, need, elem_align)
			} else {
				final_bytes, aerr = runtime.mem_alloc_non_zeroed(need, elem_align, caller)
			}
			if aerr != nil || len(final_bytes) < need {
				if class != .Blocks && raw_data(final_bytes) != nil {
					runtime.mem_free_with_size(raw_data(final_bytes), len(final_bytes), caller)
				}
				ok = false
			} else {
				final_data = raw_data(final_bytes)
			}
		}
	}
	if !ok {
		// Release every element allocated on the heap in `.Direct` mode so zero memory leaks before serial retry.
		// `.Direct` only runs with `caller == runtime.heap_allocator()` and `opts.budget.memory == 0`, so using
		// `caller` for `rel.scratch` avoids partial `release` failure (and retry double-free) under tight `opts.scratch`.
		if class == .Direct && .Frees in elem_meta.flags {
			elem_rec := element_of(list.owner)
			ctx := context
			ctx.allocator = caller
			rel := Reader {
				base      = raw_data(src),
				len       = u64(len(src)),
				plan      = plan,
				format    = format,
				allocator = caller,
				caller    = caller,
				scratch   = caller,
				ctx       = ctx,
			}
			for k in 0 ..< n_parts {
				l := outs[k].list
				if l.data == nil {
					continue
				}
				for i in 0 ..< l.len {
					_ = release(&rel, elem_rec, uintptr(l.data) + uintptr(i * elem_size), 0)
				}
			}
		}
		return false
	}
	if need > 0 {
		Gather_Job :: struct {
			dst:       [^]u8,
			outs:      []Worker_Out,
			elem_size: int,
		}
		gather :: proc(arg: rawptr, k: int) {
			g := (^Gather_Job)(arg)
			l := g.outs[k].list
			if l.len > 0 {
				intrinsics.mem_copy_non_overlapping(g.dst[g.outs[k].offset * g.elem_size:], l.data, l.len * g.elem_size)
			}
		}
		gj := Gather_Job{dst = ([^]u8)(final_data), outs = outs[:n_parts], elem_size = elem_size}
		if need >= 1 << 18 && n_parts >= 2 {
			tape.fan_each(opts.runner, n_parts, gather, &gj)
		} else {
			for k in 0 ..< n_parts {
				gather(&gj, k)
			}
		}
	}
	write_list(list.dest, list.owner.kind, final_data, total, total, caller)
	return true
}

// Restores `target` to its exact pre-read bytes from `h.before` and `h.held`, releasing anything allocated into it.
// Uses unbudgeted `undo_scratch` when supplied so rollback succeeds even after `pool.limit` has been exhausted.
@(private = "file")
undo_target :: proc(h: ^Reader, target: rawptr, undo_scratch := runtime.Allocator{}) {
	saved := h.scratch
	if undo_scratch.procedure != nil {
		h.scratch = undo_scratch
	}
	defer h.scratch = saved
	root_rec := (^Record)(uintptr(h.plan.root) - size_of(Record))
	_ = reset(h, root_rec, uintptr(target), true)
}
