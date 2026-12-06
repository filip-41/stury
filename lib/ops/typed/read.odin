package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The read is a walk hook. Its registers: `b` points one past the record that reads the next value, `c` is the struct
// the members are read into or the list's next element, and `a` is one past the list's room, or `NO_LIMIT` outside a
// list, so one compare guards every value and a value in a struct pays no branch on what holds it.

// The options of a typed read beyond the read's `tape.Options`.
Unmarshal_Options :: struct {
	// A string with nothing to decode, and a `Raw`, is a slice of the text in place of a copy, so the text must outlive
	// the target. Without it each string the read copies is one allocation of its own, which the caller frees alone,
	// and an arena as the read's allocator gives the speed of one block for all of them.
	borrow_strings: bool,
	// A member the type does not name refuses the read, where by default the read passes it.
	refuse_unknown: bool,
	// When set, a refusal fills it with the path from the target's root to the value refused: a member by its key, an
	// element by its index. A name is the plan's, or a span of the text for a map's key, as written. A read with no
	// `plan` frees the plan it makes, so it names a member whose key the plan spelled (unescaped) by its Odin name.
	path:           ^[dynamic]tape.Step,
	// The plan of the target's type to read by, made once and shared by any number of reads. A read with none makes
	// one for the call.
	plan:           ^Plan,
}

@(private)
NO_LIMIT :: max(u64)

// An open container, with the registers its close gives back. `seen` holds which members of a struct were read, kept
// from the first key that arrives out of order, as until then the cursor says, with `SEEN_ON` set then, and `run` is
// the cursor the members marked last reached (or for a `.Raw` container, its opening byte offset; for a `.Bit_Set`,
// its next element index; for a pre-populated `.Map`, pointer to its `first_met` set). A struct's or a fixed array's
// `seen` has `SEEN_TARGET` when its bytes may hold the target's own values, and a map's is 1 when the map held entries
// at its open. `data` is a list's first element, a map, a fixed array or bit set's base, or a wide struct's bitset.
// `owner` reads the container and `target` is where it goes when the record before `b` is a wrapper's.
@(private)
Frame :: struct {
	a, b, c: u64,
	seen:    u64,
	data:    rawptr,
	run:     u64,
	owner:   ^Record,
	target:  uintptr,
}

// The bits of `Frame.seen` past the members' own: `SEEN_ON` once the struct's members are tracked, `SEEN_WIDE` when
// members from `SEEN_BITS` on are tracked in the words at `Frame.data`, and `SEEN_TARGET` when the bytes of the struct
// or fixed array may hold the target's own values, as the read did not make them.
@(private)
SEEN_ON :: u64(1) << 63

@(private)
SEEN_WIDE :: u64(1) << 62

@(private)
SEEN_TARGET :: u64(1) << 61

@(private)
SEEN_BITS :: 61

// The open levels a read keeps in its own frame. A deeper text moves them to the read's scratch allocator.
@(private)
FRAME_ROOM :: 64

// The target bytes a read keeps in its own frame. A larger target's are kept in the read's scratch allocator.
@(private)
BEFORE_ROOM :: 128

// Cold state flags of `Reader`, packed into one byte inside Cache Line 0.
@(private = "file")
Reader_Flag :: enum u8 {
	First,       // repeated keys under `.First`
	Unknown,     // `refuse_unknown`
	Made,        // the read made its plan, and frees it on return
	Dead,        // a refusal ended the read, and the walk judges the rest of the text
	Fresh,       // the last map key read made a new entry, which an empty cell takes back
	Worker_List, // parallel worker's top-level list (`h.sp == 2`) allocates its temporary element buffer from `scratch`
}

@(private)
Reader_Flags :: bit_set[Reader_Flag; u8]

// The state of one read, which a format's walk reaches through its hook, a `Text_Reader`, a `Refusing_Reader` or a
// `Cells_Reader`. Hot fields sit first so all per-token fields and `expected` fit in Cache Line 0, while keeping
// `Text_Reader.reader` at offset 0 so `&h.reader` requires no pointer adjustment.
@(private)
Reader :: struct {
	base:             [^]u8,
	len:              u64,
	frames:           [^]Frame,
	sp:               int,
	room:             int, // the frames `frames` holds
	borrow:           bool,
	flags:            Reader_Flags,
	plan:             ^Plan,
	expected:         ^hook.Expected_Memo, // used by `Text_Reader` walks with `.Expects`
	// Cold fields past Cache Line 0.
	home:             [^]Frame, // the frames in the read's caller's frame
	format:           ^tape.Format,
	err:              tape.Error, // the first refusal
	// The registers of the outermost wrapper whose element is being read, nil outside one. A refusal of the element is
	// the wrapper's, as its registers name the element's place.
	outer:            ^hook.Regs,
	path:             ^[dynamic]tape.Step,
	map_keys:         []tape.Token, // each open map frame's last key when `path != nil`, indexed by frame
	zero:             []u8, // zeroes as wide as the widest map value read, for a new entry
	key:              [2]u64, // the last map key read
	// The target, and its bytes as the read found them, so a repeat frees what the read put in the target and nothing
	// the target held, and sets back what the target held.
	target:           uintptr,
	before:           []u8,
	// The blocks the target held that the read went into, as `before` holds the target's: its pointees and maps.
	held:             [dynamic]Held,
	optional_seconds: bool, // a date-time may omit `:SS`, set by a format whose date-time grammar allows it
	allocator:        runtime.Allocator, // the caller's, counted under `Budget.memory` (persistent result data)
	caller:           runtime.Allocator, // the one a dynamic array or map read keeps for its owner
	scratch:          runtime.Allocator, // short-lived read scratch (frames, before, held, seen, first_met, refusing tables)
	ctx:              runtime.Context,
}

// A block the target held that the read went into: a pointee at `at` with its bytes as the read found them, or a map
// whose header is at `at` with a copy of the entries it held.
@(private)
Held :: struct {
	at:      uintptr,
	bytes:   []u8,
	entries: runtime.Raw_Map,
	info:    ^runtime.Map_Info,
}

// The hook of a read of a format whose values carry their kinds, as JSON's, CBOR's and TOML's do.
Text_Reader :: struct {
	using reader: Reader,
	protocol:     hook.Protocol({.Skips, .Expects}, hook.Unused, hook.Unused, hook.Unused),
}

// The hook of a read under `.Refuse`: a `Reader` given every token of the text, which judges the keys of each object as
// it closes via `hook.Open_Keys`, so a key repeated in any object — including skipped subtrees or past a refusal —
// ends the read with `.Duplicate_Key` at its first byte. The walk skips nothing, so the hook tracks skipped values.
Refusing_Reader :: struct {
	using reader: Reader,
	passing:      int,  // containers open in a value the read passes
	ends:         bool, // the `End` that closes the value passed goes to the read, which took its opening
	value:        bool, // the next value is one the read passes, as it passed its key
	done:         bool, // the read takes no more tokens
	keys:         hook.Open_Keys,
	keys_room:    [hook.OPEN_KEYS_INLINE]hook.Open_Key,
	protocol:     hook.Protocol({}, hook.Unused, hook.Unused, hook.Unused),
}

#assert(offset_of(Text_Reader, reader) == 0)
#assert(offset_of(Text_Reader, expected) + size_of(^hook.Expected_Memo) <= 64)
when size_of(uintptr) == 8 {
	#assert(size_of(Frame) == 64)
}

// The text reader's hook, `reader_hook` with `number` the format's reader of a number token.
text_hook :: #force_inline proc "contextless" (h: ^Text_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) {
	return reader_hook(&h.reader, s, t, number, false)
}

// The refusing reader's hook: records every key and container boundary in `h.keys`, then forwards `t` to `reader_hook`
// unless the read is passing it. Always returns `.Next` because `Refusing_Reader.protocol` declares `{}`.
refusing_hook :: #force_inline proc "contextless" (h: ^Refusing_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) {
	hook.open_keys_token(&h.keys, t)
	if h.done || .Dead in h.flags {
		return s, .Next
	}
	if h.passing > 0 {
		if t.role == .Value && t.kind >= .Array {
			h.passing += -1 if t.kind == .End else 1
			if h.passing == 0 && h.ends {
				h.ends = false
				r, _ := reader_hook(&h.reader, s, t, number, false)
				return r, .Next
			}
		}
		return s, .Next
	}
	if h.value && t.role == .Value {
		h.value = false
		if t.kind == .Array || t.kind == .Object {
			h.passing, h.ends = 1, false
		}
		return s, .Next
	}
	r, action := reader_hook(&h.reader, s, t, number, false)
	#partial switch action {
	case .Skip:
		if t.role == .Key {
			h.value = true
		} else if t.kind == .Array || t.kind == .Object {
			h.passing, h.ends = 1, true
		}
	case .Rest:
		h.done = true
	}
	return r, .Next
}

// Frees any heap buffer grown by `h.keys`. Safe to invoke repeatedly.
@(private)
refusing_free :: #force_inline proc "contextless" (h: ^Refusing_Reader) {
	hook.open_keys_destroy(&h.keys)
}

// The error of a refusing read whose walk ended with `err`: judges objects still open, frees `h.keys`, and returns
// `.Duplicate_Key` at the earliest repeated key unless a walk fault precedes it or duplicate-key memory failed
// (`refused != nil` takes precedence over `repeat` because an earlier duplicate in an outer object may have been missed).
@(require_results)
refusing_end :: proc "contextless" (h: ^Refusing_Reader, err: tape.Error, rules: ^tape.Rules) -> tape.Error {
	hook.open_keys_finish(&h.keys)
	refused, repeat := h.keys.refused, h.keys.repeat
	hook.open_keys_destroy(&h.keys)
	if refused != nil {
		return err if err != nil else refused
	}
	if repeat != hook.NO_REPEAT {
		if f, is_fault := err.(tape.Fault); err == nil || is_fault && f.at > repeat {
			return tape.Fault{at = repeat, rules = rules, kind = .Duplicate_Key}
		}
	}
	return err
}

// The records a refused read reads every token by: a `Dead` record, which takes every value to a cold path, and an
// `End` record, which every key misses.
@(private, rodata)
DEAD_BLOCK := [2]Record{{word = NO_KEY, kind = .Dead}, {word = NO_KEY, kind = .End}}

// The records of a struct read by position (and of frame 1's sentinel in parallel list workers): a `Position` record
// taking every element to a cold path, and an `End` record.
@(private, rodata)
POSITION_BLOCK := [2]Record{{word = NO_KEY, kind = .Position}, {word = NO_KEY, kind = .End}}

// The registers of a refused read: no room, so every value takes the list's cold path.
@(private)
dead_regs :: #force_inline proc "contextless" () -> hook.Regs {
	return {0, u64(uintptr(&DEAD_BLOCK[1])), 0}
}

// Reads `src`, a text of `format`, into `target`, a value of type `T`, by `uopts.plan` or by a plan made for the call,
// through `walk`, the format's walk for hook `H`, a `Text_Reader`, a `Refusing_Reader` or a `Cells_Reader`. `tag` is the
// format's struct tag key. A plan for another type or tag is `Bad_Option{"plan"}`, a nil target `Bad_Option{"target"}`,
// and a text in pieces `Bad_Option{"pieces"}`. Repeated keys follow `opts.dups`, the format's own for `.Default`.
// `.All` and `.Group` are `Bad_Option{"dups"}`, as a member holds one value. The read takes `.Refuse` as `.Last`, as the
// repeats it refuses are judged by a `Refusing_Reader` or by the format, which faults on a repeat or judges the header
// of a delimited text before the read. A member the text does not hold keeps the target's value, and a value the type
// does not take is a `Fault` of kind `.Refused`, whose detail is a `Typed_Refusal`, at the value's first byte, unless the
// text fails as the format's `validate` fails it, which is then the error. Each string and list is an allocation of its
// own from `caller`, so an arena gives the speed of one block, and under `uopts.borrow_strings` a string with nothing to
// decode is a span of `src`.
//
// Error ownership: on any non-nil error, internal reader scratch is freed before return, while `target` is NOT rolled
// back — any fields, strings, slices, maps, or pointers already written into `target` remain structurally valid and are
// owned by `caller`. Callers using a general-purpose allocator must free partial allocations in `target` on error, or
// pass an arena that can be reset or destroyed wholesale.
@(require_results)
read :: proc(src: []u8, target: rawptr, T: typeid, format: ^tape.Format, tag: string, opts: tape.Options, uopts: Unmarshal_Options, caller: runtime.Allocator, $H: typeid, $walk: proc "contextless" (src: []u8, opts: tape.Options, h: ^H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool)) -> tape.Error {
	if uopts.path != nil {
		clear(uopts.path)
	}
	if e := tape.options_refused(format, opts); e != nil {
		return e
	}
	if target == nil {
		return tape.Bad_Option{"target"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	dups := format.dups if opts.dups == .Default else opts.dups
	if dups == .All || dups == .Group {
		return tape.Bad_Option{"dups"}
	}
	// Unzeroed backing for a one-shot plan so cached-plan calls skip zeroing `size_of(Plan)` bytes.
	made_buf: [size_of(Plan) / size_of(u64)]u64 = ---
	#assert(size_of(made_buf) == size_of(Plan))
	#assert(align_of(Plan) <= align_of(u64))
	plan := uopts.plan
	made := false
	if plan == nil {
		p := (^Plan)(&made_buf[0])
		if err := make_temp_plan(T, tag, caller, p); err != nil {
			return err
		}
		plan = p
		made = true
	} else if !plan_matches(plan, T, tag) {
		return tape.Bad_Option{"plan"}
	}
	defer if made {
		destroy_temp_plan(plan)
	}
	m_buf: [size_of(hook.Read_Budget) / size_of(u64)]u64 = ---
	#assert(size_of(m_buf) == size_of(hook.Read_Budget))
	#assert(align_of(hook.Read_Budget) <= align_of(u64))
	m := (^hook.Read_Budget)(rawptr(&m_buf[0]))
	allocator := caller
	scratch: runtime.Allocator
	if opts.budget.memory == 0 {
		scratch = hook.scratch_backing(opts, allocator)
	} else {
		allocator = hook.read_budget(m, opts, caller)
		scratch = hook.scratch(opts, allocator, nil)
	}
	frames: [FRAME_ROOM]Frame = ---
	flags := reader_flags(dups, uopts, made)
	ctx := context
	ctx.allocator = allocator
	// Unzeroed backing for `H` so `Cells_Reader.columns`/`row` and `Refusing_Reader.keys_room` are not zeroed on every
	// call, while every live field of `Reader` and `H` is initialized once below.
	hk_buf: [size_of(H) / size_of(u64)]u64 = ---
	#assert(size_of(hk_buf) == size_of(H))
	#assert(align_of(H) <= align_of(u64))
	hk := (^H)(&hk_buf[0])
	init_reader(hk, src, format, plan, flags, uopts.borrow_strings, uopts.path, target, allocator, caller, scratch, &ctx, frames[:])
	when H == Text_Reader {
		// Left unzeroed, as a walk reads only the entries it wrote. A `when` opens no scope, so it lives as `hk` does.
		memo: hook.Expected_Memo = ---
		hk.expected = &memo
	}
	h := &hk.reader
	frames[0] = {b = u64(uintptr(&DEAD_BLOCK[1])), seen = SEEN_TARGET}
	before: [BEFORE_ROOM]u8 = ---
	// Only `.Last` (and refusing walks that still overwrite during the walk) can call `reset` on a repeated key.
	// `.First` skips repeats, and DSV `.Refuse` rejects duplicate headers before entering `read`.
	if dups != .First && !(H == Cells_Reader && dups == .Refuse) {
		if !snapshot_before(h, target, before[:]) {
			err := tape.Error(runtime.Allocator_Error.Out_Of_Memory)
			return hook.memory_budget_error(&m.main, err) if opts.budget.memory != 0 else err
		}
	}
	regs := hook.Regs{NO_LIMIT, u64(uintptr(plan.root)), u64(uintptr(target))}
	_, err, _ := walk(src, opts, hk, &regs, scratch, &h.ctx)
	if err == nil {
		err = h.err
	} else if .Dead not_in h.flags {
		settle_open(h, regs, h.sp)
	}
	if h.frames != h.home || h.map_keys != nil || h.zero != nil || len(h.before) > BEFORE_ROOM || h.held != nil {
		cleanup_reader(h, BEFORE_ROOM)
	}
	return hook.memory_budget_error(&m.main, err) if opts.budget.memory != 0 else err
}

// Cold wrapper for one-shot `plan_make` so cached-plan reads keep it out of their hot blocks.
@(private, cold)
make_temp_plan :: #force_no_inline proc(T: typeid, tag: string, caller: runtime.Allocator, out: ^Plan) -> tape.Error {
	p, err := plan_make(T, tag, {}, caller)
	if err == nil {
		out^ = p
	}
	return err
}

@(private, cold)
destroy_temp_plan :: #force_no_inline proc(plan: ^Plan) {
	plan_destroy(plan)
}

@(private)
plan_matches :: #force_inline proc "contextless" (plan: ^Plan, T: typeid, tag: string) -> bool {
	return plan.type == T && len(plan.tag) == len(tag) && (raw_data(plan.tag) == raw_data(tag) || plan.tag == tag)
}

@(private)
reader_flags :: proc "contextless" (dups: tape.Duplicates, uopts: Unmarshal_Options, made: bool) -> (flags: Reader_Flags) {
	if dups == .First {
		flags += {.First}
	}
	if uopts.refuse_unknown {
		flags += {.Unknown}
	}
	if made {
		flags += {.Made}
	}
	return
}

// Initializes `hk` and its embedded `Reader` over `src` with inline `frames`. For `Text_Reader`, callers with
// `.Expects` walks must assign a stack-local `^hook.Expected_Memo` to `hk.expected` after calling `init_reader`.
@(private)
init_reader :: #force_inline proc(
	hk: ^$H,
	src: []u8,
	format: ^tape.Format,
	plan: ^Plan,
	flags: Reader_Flags,
	borrow: bool,
	path: ^[dynamic]tape.Step,
	target: rawptr,
	allocator, caller, scratch: runtime.Allocator,
	ctx: ^runtime.Context,
	frames: []Frame,
) {
	h := &hk.reader
	h^ = {
		base      = raw_data(src),
		len       = u64(len(src)),
		frames    = raw_data(frames),
		sp        = 1,
		room      = len(frames),
		borrow    = borrow,
		flags     = flags,
		plan      = plan,
		home      = raw_data(frames),
		format    = format,
		path      = path,
		target    = uintptr(target),
		allocator = allocator,
		caller    = caller,
		scratch   = scratch,
		ctx       = ctx^,
	}
	h.held.allocator = scratch
	when H == Cells_Reader {
		hk.replay = {}
		hk.dropped = 0
		hk.taken = 0
		hk.alike = true
		hk.learn = .Before
		hk.cols = 0
	} else when H == Refusing_Reader {
		hk.passing = 0
		hk.ends = false
		hk.value = false
		hk.done = false
		hook.open_keys_init(&hk.keys, hk.keys_room[:], src, format, scratch, &h.ctx)
	} else {
		hk.expected = nil
	}
}

@(private)
snapshot_before :: #force_inline proc(h: ^Reader, target: rawptr, before_buf: []u8) -> bool {
	size := uint(h.plan.size)
	if size <= uint(len(before_buf)) {
		#no_bounds_check h.before = before_buf[:size]
	} else {
		block, berr := runtime.mem_alloc_non_zeroed(int(size), 1, h.scratch)
		if berr != nil || len(block) < int(size) {
			if raw_data(block) != nil {
				runtime.mem_free_with_size(raw_data(block), len(block), h.scratch)
			}
			return false
		}
		#no_bounds_check h.before = block[:size]
	}
	if size > 0 {
		intrinsics.mem_copy_non_overlapping(raw_data(h.before), target, int(size))
	}
	return true
}

@(private, cold)
cleanup_reader :: #force_no_inline proc(h: ^Reader, before_room: int) {
	if h.frames != h.home {
		runtime.mem_free_with_size(h.frames, h.room * size_of(Frame), h.scratch)
	}
	if h.map_keys != nil {
		runtime.mem_free_with_size(raw_data(h.map_keys), len(h.map_keys) * size_of(tape.Token), h.scratch)
	}
	if h.zero != nil {
		runtime.mem_free_with_size(raw_data(h.zero), len(h.zero), h.scratch)
	}
	if len(h.before) > before_room {
		runtime.mem_free_with_size(raw_data(h.before), len(h.before), h.scratch)
	}
	if h.held != nil {
		held_free(h)
	}
}
