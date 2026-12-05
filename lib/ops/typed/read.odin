package typed

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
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
@(private)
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

// The hook of a read of a delimited text, whose records hold cells by the header's places. Once row 0's keys map
// its columns to members, every later fixed-width record is replayed as each cell arrives with no key, with `b` at its
// column.
Cells_Reader :: struct {
	using reader: Reader,
	replay:       hook.Replay,
	dropped:      u64,
	taken:        int,
	alike:        bool,
	learn:        Learn,
	cols:         u8, // saturating count of keys seen in row 0 (caps replay at `hook.COLUMN_BITS`)
	columns:      [hook.COLUMN_BITS]Column, // each column the first record took, in its order
	row:          [2]Record, // the records of a target that is one row, which `one_row` reads its records by
	protocol:     hook.Protocol({.Skips, .Columns, .Cell_Values}, hook.Unused, hook.Unused, hook.Unused),
}

// A column of a replayed record: the record that reads its cell, the member's place, and how a cell with nothing to
// decode is read with no call.
@(private = "file")
Column :: struct {
	rec:    ^Record,
	offset: u32,
	kind:   Read_Kind,
	read:   Cell_Read,
}

#assert(offset_of(Text_Reader, reader) == 0)
#assert(offset_of(Text_Reader, expected) + size_of(^hook.Expected_Memo) <= 64)
when size_of(uintptr) == 8 {
	#assert(size_of(Frame) == 64)
	#assert(size_of(Column) == 16)
}

// How a replayed record reads a cell with nothing to decode.
@(private = "file")
Cell_Read :: enum u8 {
	Hook, // through the hook, as a kind the replay has no read of its own for
	String,
	I64,
	F64,
	Number, // another number kind, through `store_number`
	Bool,
}

// Where a `Cells_Reader` stands in learning its columns.
@(private = "file")
Learn :: enum u8 {
	Before, // no record opened yet
	Learning, // in the first record
	Ready, // the first record mapped every column it took
	Off, // the columns are read by their keys
}

// The open frames while a delimited text's record is open: the read's own, the root list's and the record's.
@(private = "file")
RECORD_SP :: 3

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

// The delimited reader's hook: `reader_hook` for cells, which learns the columns in the first record and replays the
// records after it as each cell arrives.
cells_hook :: #force_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) {
	if h.replay.replays {
		return replay_cell(h, s, t, number)
	}
	if h.learn == .Ready && t.kind == .Object && t.role == .Value && h.sp == RECORD_SP - 1 && h.replay.fixed {
		// `t.kind == .Object` is constant here so LLVM folds `reader_hook` to only the struct open path.
		r, a := reader_hook(&h.reader, s, t, number, true)
		if a == .Next && h.sp == RECORD_SP {
			// The record's cells come with no keys, each read by its column.
			h.replay.replays = true
			r.b = u64(uintptr(&h.columns[0]))
		}
		return r, a
	}
	return learn_columns(h, s, t, number)
}

// `cells_hook` before columns are mapped: intercepts single-row targets (`one_row`), maps row 0's columns for struct
// targets, and disables replay on non-object rows, non-struct targets, taken columns at index >= `hook.COLUMN_BITS`,
// repeated struct columns, or refusals.
@(private = "file")
learn_columns :: #force_no_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) {
	#partial switch h.learn {
	case .Before:
		if t.kind == .Array && h.sp == 1 {
			#partial switch (^Record)(uintptr(s.b) - size_of(Record)).kind {
			case .Struct, .Required, .Map:
				return one_row(h, s, t)
			}
		}
		if t.role == .Value && h.sp == RECORD_SP - 1 {
			if t.kind == .Object {
				kind := (^Record)(uintptr(s.b) - size_of(Record)).kind
				h.learn = .Learning if kind == .Struct || kind == .Required else .Off
				h.cols = 0
			} else if t.kind == .Array {
				h.learn = .Off
			}
		}
	case .Learning:
		r, a := reader_hook(&h.reader, s, t, number, true)
		if .Dead in h.flags {
			h.learn = .Off
		} else if t.role == .Key {
			col := h.cols
			if h.cols < hook.COLUMN_BITS {
				h.cols += 1
			}
			if a == .Next {
				column := (^Record)(uintptr(r.b) - size_of(Record))
				// Disable replay if a taken column lies at/past `COLUMN_BITS` (bit 63 collapses all trailing columns)
				// or repeats a member under `.Last` (compare `meta`, catching solo record copies on `a,b,a`).
				repeated := col >= hook.COLUMN_BITS || h.taken == hook.COLUMN_BITS
				for taken in h.columns[:h.taken] {
					repeated ||= taken.rec.meta == column.meta
				}
				if repeated {
					h.learn = .Off
				} else {
					read := Cell_Read.Hook
					#partial switch column.kind {
					case .String: read = .String
					case .I64: read = .I64
					case .F64: read = .F64
					case .I8 ..= .I32, .U8 ..= .F32: read = .Number
					case .Bool: read = .Bool
					}
					h.columns[h.taken] = {column, column.offset, column.kind, read}
					h.taken += 1
				}
			}
		} else if t.kind == .End && h.sp == RECORD_SP - 1 {
			h.learn = .Ready
		}
		return r, a
	}
	return reader_hook(&h.reader, s, t, number, true)
}

// Opens the text `t` for a single-row target (a struct or map): copies the target's record into `h.row[0]` with
// `stride = 1` and limit `a = s.c + 1` so row 0 advances `c` to `a`, and any second row hits `grow_list` -> `.Too_Many`
// via `POSITION_BLOCK`.
@(private = "file")
one_row :: #force_no_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action) {
	h.row[0] = (^Record)(uintptr(s.b) - size_of(Record))^
	h.row[1] = {word = NO_KEY, kind = .End}
	h.row[0].stride = 1
	f, ok := push(&h.reader, s, nil)
	if !ok {
		return refuse_memory(&h.reader, s, t)
	}
	f.b, f.owner, f.seen = u64(uintptr(&POSITION_BLOCK[1])), &POSITION_BLOCK[0], h.frames[0].seen & SEEN_TARGET
	return {s.c + 1, u64(uintptr(&h.row[1])), s.c}, .Next
}

// Reads one token of a replayed fixed-width record: each cell by the column at `b`, and `.End` closing the record.
// Invariants for `#no_bounds_check`: `h.replay.replays` is true only while a fixed-width record is open
// (`h.sp == RECORD_SP >= 1`), no `.Key` or fact tokens arrive inside a replayed record, `s.b` points within
// `h.columns[:h.taken]`, and for plain string cells `t.lo + u64(t.n) <= h.len`.
@(private = "file")
replay_cell :: #force_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) #no_bounds_check {
	if t.kind == .End {
		h.replay.replays = false
		h.sp -= 1
		f := &h.frames[h.sp]
		return {f.a, f.b, f.c + u64((^Record)(uintptr(f.b) - size_of(Record)).stride)}, .Next
	}
	column := (^Column)(uintptr(s.b))
	next := hook.Regs{s.a, s.b + size_of(Column), s.c}
	if t.kind == .String && t.spelling & tape.SPELLING_DECODE == 0 {
		dest := uintptr(s.c) + uintptr(column.offset)
		src := h.base[:h.len]
		switch column.read {
		case .Hook:
		case .String:
			if h.borrow {
				(^string)(dest)^ = string(src[t.lo:][:t.n])
			} else if !copy_span(h, dest, t.lo, t.n) {
				return replay_refuse_memory(h, column.rec, s.c, t)
			}
			return next, .Next
		case .I64:
			if v, ok := spell.integer_short(src, t.lo, t.lo + u64(t.n)); ok {
				(^i64)(dest)^ = v
				return next, .Next
			}
		case .F64:
			if v, ok := spell.float_short(src, t.lo, t.lo + u64(t.n)); ok {
				(^f64)(dest)^ = v
				return next, .Next
			}
		case .Number:
			if v, ok := spell.number_short(src, t.lo, t.lo + u64(t.n)); ok && store_number(column.kind, v, dest, t.n) {
				return next, .Next
			}
		case .Bool:
			if bval, bok := match_bool_word(raw_data(src), t.lo, u64(len(src)), t.n); bok {
				(^bool)(dest)^ = bval
				return next, .Next
			}
		}
	}
	return replay_cold(h, s, t, number)
}

// Ends replay and refuses on allocation failure inside a replayed string cell without perturbing `replay_cell`'s CFG.
@(private = "file")
replay_refuse_memory :: #force_no_inline proc "contextless" (h: ^Cells_Reader, rec: ^Record, c: u64, t: tape.Token) -> (hook.Regs, hook.Action) {
	h.replay.replays = false
	return refuse_memory(h, {NO_LIMIT, u64(uintptr(rec)) + size_of(Record), c}, t)
}

// A replayed record's cell its column does not read in place, read through the hook by the column's record. A refusal
// ends the replay, so the record's other tokens reach the refused read's state.
@(private = "file")
replay_cold :: #force_no_inline proc "contextless" (h: ^Cells_Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number) -> (hook.Regs, hook.Action) {
	column := (^Column)(uintptr(s.b))
	r, a := reader_hook(&h.reader, {NO_LIMIT, u64(uintptr(column.rec)) + size_of(Record), s.c}, t, number, true)
	if .Dead in h.flags {
		h.replay.replays = false
		return r, a
	}
	return {s.a, s.b + size_of(Column), s.c}, a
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

// The hook. A value's open takes no call on the hot kinds, and a key takes none when it is the one the struct expects
// next. `number` is the format's reader of a number token, and `CELLS` says the format's values have no kind of their
// own, as a delimited text's cells: a cell is text for a string and read by its field otherwise, and an empty one is
// absent.
// Invariants for `#no_bounds_check`: `h.sp >= 1` at every `.End` (`close_container` restores `h.sp = 1` when `.Dead`),
// `h.sp < h.room` holds after `frames_grow`, `s.b` points into a valid plan record block (so `owner.meta` indexes
// `h.plan.meta`), and the walk guarantees `t.lo + u64(t.n) <= h.len` for plain string/number tokens.
@(private)
reader_hook :: #force_inline proc "contextless" (h: ^Reader, s: hook.Regs, t: tape.Token, $number: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number, $CELLS: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	s := s
	if t.role == .Key {
		if hook.expected_hit(h, (^Record)(uintptr(s.b)), t, h.base, h.len, key_rest) {
			s.b += size_of(Record)
			return s, .Next
		}
		return key_miss(h, {s.a, s.b, s.c}, t)
	}
	if t.role != .Value {
		return s, .Next
	}
	if t.kind == .End {
		h.sp -= 1
		f := &h.frames[h.sp]
		owner := (^Record)(uintptr(f.b) - size_of(Record))
		if f.seen & SEEN_ON == 0 && (owner.kind == .Struct || owner.kind == .Required && s.b >= u64(uintptr(owner.first)) + u64(h.plan.meta[owner.meta].required) * size_of(Record)) {
			return {f.a, f.b, f.c + u64(owner.stride)}, .Next
		}
		return close_container(h, f, {s.a, s.b, s.c}, t)
	}
	if s.c >= s.a {
		a: hook.Action
		ok: bool
		if s, a, ok = grow_list(h, {s.a, s.b, s.c}, t); !ok {
			return s, a
		}
	}
	rec := (^Record)(uintptr(s.b) - size_of(Record))
	dest := uintptr(s.c) + uintptr(rec.offset)
	value: #partial switch t.kind {
	case .String:
		if rec.kind != .String {
			if rec.kind == .Enum && t.spelling & tape.SPELLING_DECODE == 0 && h.plan.options.enums == .Name && store_enum_plain(h, t, &h.plan.meta[rec.meta], dest) {
				break value
			}
			if rec.kind == .Union && store_union_scalar(h, t, rec, dest, number) {
				break value
			}
			if rec.kind == .Time {
				// A refused time is read again by the cold path, which names the refusal.
				if detail, oom := store_time(h, t, dest, number); detail == .None && !oom {
					break value
				}
			}
			when CELLS {
				// A cell of a number or boolean field is read from its text here, and one that spells neither in the
				// cold path.
				if t.spelling & tape.SPELLING_DECODE == 0 {
					if rec.kind >= .I8 && rec.kind <= .F64 {
						if n, ok := spell.number_strict(h.base[:h.len], t.lo, t.lo + u64(t.n)); ok && store_number(rec.kind, n, dest, t.n) {
							break value
						}
					} else if rec.kind == .Bool {
						if bval, bok := match_bool_word(h.base, t.lo, h.len, t.n); bok {
							(^bool)(dest)^ = bval
							break value
						}
					}
				}
			}
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		if _, ok := store_text(h, t, dest, false); !ok {
			return refuse_memory(h, {s.a, s.b, s.c}, t)
		}
	case .Number:
		if rec.kind < .I8 || rec.kind > .F64 {
			if rec.kind == .Maybe && store_maybe_number(rec, &h.plan.meta[rec.meta], dest, number(h.base[:h.len], t), t.n) {
				break value
			}
			if rec.kind == .Union && store_union_scalar(h, t, rec, dest, number) {
				break value
			}
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		n := number(h.base[:h.len], t)
		if !store_number(rec.kind, n, dest, t.n) {
			return number_cold(h, {s.a, s.b, s.c}, t, n)
		}
	case .True, .False:
		if rec.kind != .Bool {
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		(^bool)(dest)^ = t.kind == .True
	case .Object:
		if rec.kind != .Struct && rec.kind != .Required {
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		if h.sp == h.room && !frames_grow(h) {
			return refuse_memory(h, {s.a, s.b, s.c}, t)
		}
		// A struct in place in the bytes of the frame below takes its `SEEN_TARGET`, which a list's and a map's lack.
		held := h.frames[h.sp - 1].seen & SEEN_TARGET
		f := &h.frames[h.sp]
		h.sp += 1
		f.a, f.b, f.c, f.seen = s.a, s.b, s.c, held
		return {NO_LIMIT, u64(uintptr(rec.first)), u64(dest)}, .Next
	case .Array:
		if rec.kind != .Slice && rec.kind != .Dynamic {
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		if h.sp == h.room && !frames_grow(h) {
			return refuse_memory(h, {s.a, s.b, s.c}, t)
		}
		f := &h.frames[h.sp]
		h.sp += 1
		f.a, f.b, f.c, f.seen, f.data = s.a, s.b, s.c, 0, nil
		return {0, u64(uintptr(rec.first)), 0}, .Next
	case .Null:
		// A delimited text's empty cell is absent, which the cold path reads.
		if CELLS || rec.kind != .Maybe && rec.kind != .Ptr {
			return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
		}
		store_null(rec, &h.plan.meta[rec.meta], dest)
	case:
		return indirect(h, {s.a, s.b, s.c}, t, number, CELLS)
	}
	s.c += u64(rec.stride)
	return s, .Next
}

// Whether the middle bytes past the first eight and before the last eight of the `n`-byte key at `p` are those of
// record `k`'s name.
// Invariant for `#no_bounds_check`: called only after proving `n > 16`, `k.word` matched (so
// `len(h.plan.meta[k.meta].name) == n` and `k.meta < len(h.plan.meta)`), `t.lo + n <= h.len`, and both `p[:8]` and
// `p[n - 8:n]` already match `name`.
@(private, cold)
key_rest :: #force_no_inline proc "contextless" (h: ^Reader, k: ^Record, p: [^]u8, n: u64) -> bool #no_bounds_check {
	return string(p[8:n - 8]) == h.plan.meta[k.meta].name[8:n - 8]
}

// Stores number `n` (whose token has `tok_len` bytes) at `dest` as a record of `kind` reads it, false when it does not
// fit there exactly, as an integer out of range, a fraction for an integer, `-0` into a float, or a float `f32` may
// round twice.
// Invariant for `#no_bounds_check`: `kind` is a valid `Read_Kind` enum value indexing `INT_LO` and `INT_HI`.
@(private)
store_number :: #force_inline proc "contextless" (kind: Read_Kind, n: spell.Number, dest: uintptr, tok_len: u32) -> bool #no_bounds_check {
	#partial switch kind {
	case .I64:
		if n.kind == .Int {
			(^u64)(dest)^ = n.bits
			return true
		}
	case .F64:
		if n.kind == .Float {
			(^u64)(dest)^ = n.bits
			return true
		}
		// `-0` reads as the integer 0 with `tok_len >= 2`, which the cold path gives its sign; plain `0` has `tok_len == 1`.
		if n.kind == .Int && (n.bits != 0 || tok_len == 1) {
			(^f64)(dest)^ = f64(i64(n.bits))
			return true
		}
	case .F32:
		if n.kind == .Float {
			u := n.bits & 0x7FFF_FFFF_FFFF_FFFF
			if (u - F32_NORMAL_BITS <= F32_MAX_BITS - F32_NORMAL_BITS || u == 0) && u & (1 << 29 - 1) != 1 << 28 {
				(^f32)(dest)^ = f32(transmute(f64)n.bits)
				return true
			}
		} else if n.kind == .Int && (n.bits != 0 || tok_len == 1) {
			(^f32)(dest)^ = f32(i64(n.bits))
			return true
		}
	case .I8 ..= .I32, .U8 ..= .U64:
		v := i64(n.bits)
		if n.kind == .Int && v >= INT_LO[kind] && v <= INT_HI[kind] {
			write_int(dest, n.bits, (u8(kind) - u8(Read_Kind.I8)) & 3)
			return true
		}
	}
	return false
}

// Writes the low `1 << log2_size` bytes (`log2_size` in `0..=3` for 1, 2, 4, 8 bytes) of `v` at `dest`.
@(private)
write_int :: #force_inline proc "contextless" (dest: uintptr, v: u64, log2_size: u8) {
	switch log2_size {
	case 0:
		(^u8)(dest)^ = u8(v)
	case 1:
		(^u16)(dest)^ = u16(v)
	case 2:
		(^u32)(dest)^ = u32(v)
	case:
		(^u64)(dest)^ = v
	}
}

@(private)
F32_NORMAL_BITS :: u64(0x3810_0000_0000_0000) // binary64 bit pattern of 2^-126 (smallest normal f32)

@(private = "file")
F32_MAX_BITS :: u64(0x47EF_FFFF_E000_0000) // binary64 bit pattern of max(f32)

// The record that reads the container a frame holds.
@(private)
frame_owner :: #force_inline proc "contextless" (f: ^Frame) -> ^Record {
	r := (^Record)(uintptr(f.b) - size_of(Record))
	return f.owner if wrapper(r.kind) else r
}

// Whether a record of `kind` wraps the record that reads its value, as a `Position` record passes each element to a
// member, so a frame it saved the registers of names its owner and destination itself.
@(private)
wrapper :: #force_inline proc "contextless" (kind: Read_Kind) -> bool {
	return kind == .Maybe || kind == .Ptr || kind == .Union || kind == .Position
}

// `true` and `false` read in one 8-byte load when at least 8 bytes remain in `src`.
// Precondition for `#no_bounds_check`: `base` holds at least `hi_len` bytes, so `lo + 8 <= hi_len` guarantees
// `kernel.load8(base[lo:])` is in bounds.
@(private = "file")
match_bool_word :: #force_inline proc "contextless" (base: [^]u8, lo, hi_len: u64, n: u32) -> (val, ok: bool) #no_bounds_check {
	if lo + 8 <= hi_len {
		w := kernel.load8(base[lo:])
		if n == 4 && u32(w) == 0x6575_7274 || n == 5 && w & 0xFF_FFFF_FFFF == 0x65_736C_6166 {
			return n == 4, true
		}
	}
	return false, false
}

// Replays a built `tape.Document` subtree into `text_hook` for formats (such as columnar formats) whose `unmarshal`
// walks a materialized `tape.Document` (including `Tabular_Ext` virtual keys).
emit_doc_subtree :: proc(
	doc: ^tape.Document,
	at: tape.Node_Index,
	h: ^Text_Reader,
	regs: ^hook.Regs,
	act: ^hook.Action,
	$num_fn: proc "contextless" ([]u8, tape.Node) -> spell.Number,
	a: runtime.Allocator,
	err_out: ^tape.Error,
) {
	n := doc.nodes[at]
	if n.kind == .Array {
		regs^, act^ = text_hook(h, regs^, {lo = n.lo, n = n.n, kind = .Array, role = .Value}, num_fn)
		if act^ == .Stop { return }
		if act^ == .Skip || act^ == .Rest {
			regs^, act^ = text_hook(h, regs^, {kind = .End, role = .Value}, num_fn)
			return
		}
		r := tape.Reader{doc = doc}
		it, p, cerr := tape.children(r, at, a)
		if cerr != nil {
			err_out^ = cerr
			act^ = .Stop
			return
		}
		if p != .Found {
			regs^, act^ = text_hook(h, regs^, {kind = .End, role = .Value}, num_fn)
			return
		}
		defer tape.destroy_children(&it)
		for {
			_, child, cp := tape.next_child(r, &it)
			if cp != .Found { break }
			emit_doc_subtree(doc, child, h, regs, act, num_fn, a, err_out)
			if act^ == .Stop { return }
			if act^ == .Rest { break }
		}
		regs^, act^ = text_hook(h, regs^, {kind = .End, role = .Value}, num_fn)
		return
	}
	if n.kind == .Object {
		regs^, act^ = text_hook(h, regs^, {lo = n.lo, n = n.n, kind = .Object, role = .Value}, num_fn)
		if act^ == .Stop { return }
		if act^ == .Skip || act^ == .Rest {
			regs^, act^ = text_hook(h, regs^, {kind = .End, role = .Value}, num_fn)
			return
		}
		r := tape.Reader{doc = doc}
		it, p, cerr := tape.children(r, at, a)
		if cerr != nil {
			err_out^ = cerr
			act^ = .Stop
			return
		}
		if p != .Found {
			regs^, act^ = text_hook(h, regs^, {kind = .End, role = .Value}, num_fn)
			return
		}
		defer tape.destroy_children(&it)
		for {
			key, child, cp := tape.next_child(r, &it)
			if cp != .Found { break }
			key_tok := tape.cell_key(r, it) if key == tape.NO_NODE else doc.nodes[key]
			regs^, act^ = text_hook(h, regs^, {lo = key_tok.lo, n = key_tok.n, kind = .String, role = .Key, spelling = key_tok.spelling}, num_fn)
			if act^ == .Stop { return }
			if act^ == .Skip { continue }
			if act^ == .Rest { break }
			emit_doc_subtree(doc, child, h, regs, act, num_fn, a, err_out)
			if act^ == .Stop { return }
			if act^ == .Rest { break }
		}
		regs^, act^ = text_hook(h, regs^, {kind = .End, role = .Value}, num_fn)
		return
	}
	regs^, act^ = text_hook(h, regs^, n, num_fn)
}
