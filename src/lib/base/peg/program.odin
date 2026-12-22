// Freestanding Layer-0 Parsing Expression Grammar (PEG) compiler and bytecode VM.
//
// A compiled `Program` is immutable after `compile` and safe to share across threads.
// All mutable execution state (stacks, event tape, bounded selective memo table, and
// embedded regex scratch) lives in a caller-owned `Scratch`.
package peg

import "base:runtime"
import "core:mem"
import "stury:lib/base/regex"
import "stury:lib/base/spell"

DEFAULT_MEMO_BYTES :: 320 * 1024 // 64 KiB table + 256 KiB event slab

@(private)
MAX_RULES         :: 512
@(private)
MAX_INSTS         :: 16_384
@(private)
MAX_NESTING       :: 64
@(private)
MAX_REPEAT        :: 1024
@(private)
MEMO_SLOTS        :: 4096 // 4096 * 16 B = 64 KiB direct-mapped table
@(private)
MEMO_MASK         :: MEMO_SLOTS - 1
@(private)
DEFAULT_MAX_DEPTH :: 16_384
@(private)
DEFAULT_MAX_STEPS :: u64(10_000_000)
@(private)
STEP_CHUNK        :: 256
@(private = "file")
KEEP_BYTES        :: 1 << 20 // scratch buffers grown past 1 MiB are freed by `scratch_trim`

@(private)
Op :: enum u32 {
	// Terminals
	Char,           // a = byte (0..255)
	Span,           // a = offset in Program.bytes, b = length
	Class,          // a = index in Program.classes
	Any,            // any single UTF-8 codepoint
	Regex,          // a = index in Program.regexes, b = flags (bit 0: full-input, bit 1: check_start)
	// Peephole fast paths
	Span_Class,     // a = index in Program.classes, b = min_count (0 for *, 1 for +)
	Test_Char,      // a = byte (0..255), b = alt pc on mismatch (does not consume)
	Test_Class,     // a = index in Program.classes, b = alt pc on mismatch (does not consume)
	// Control flow
	Choice,         // a = alt pc, b = lookahead mode (0: normal, 1: &e suppress events, 2: !e suppress events + error pos)
	Commit,         // a = target pc (pops choice frame)
	Partial_Commit, // a = target pc (updates top choice frame in place; fails if pos did not advance)
	Back_Commit,    // a = target pc (restores choice state and pops choice frame; for &e)
	Fail_Twice,     // pops top choice frame, restores predicate start pos/rule, and fails (for !e)
	Fail,           // triggers backtracking
	Jmp,            // a = target pc
	Call,           // a = rule_id
	Ret,            // returns from Call (records memo if active)
	End,            // match succeeded
	// Tree construction & capture events (skipped when emit == false or suppressed)
	Emit,           // a = i32(Event_Kind) or -1 to pop trailing orphaned Key, b = payload (key/const index or 0)
	Cap_Start,      // a = 1 if matching Cap_End validates coercion in recognize mode, 0 otherwise
	Cap_End,        // a = i32(Coerce_Kind)
}

@(private)
Inst :: struct {
	op:   Op,
	a, b: i32,
}
#assert(size_of(Inst) == 12)

Coerce_Kind :: enum u8 {
	None,
	Int,
	Float,
	Bool,
	Null,
	Str,
}

Event_Kind :: enum u8 {
	Open_Obj,
	Open_Arr,
	Close,
	Key,
	Const,
	Scalar,
}

Event :: struct {
	lo, hi:  u32,
	payload: u32,
	kind:    Event_Kind,
	coerce:  Coerce_Kind,
	_pad:    u16,
}
#assert(size_of(Event) == 16)

Const_Val :: union {
	bool,
	i64,
	u64,
	f64,
	string,
}
#assert(size_of(int) != 8 || size_of(Const_Val) == 24)

@(private)
Rune_Range :: struct {
	lo, hi: rune,
}

@(private)
Char_Class :: struct {
	ascii:   [2]u64,       // bitmap for ASCII bytes 0..127
	ranges:  []Rune_Range, // non-ASCII rune ranges (>= 0x80)
	raw:     string,       // source spelling including `[` and `]` for diagnostics
	negated: bool,
}

First_Set :: struct {
	bits:     [4]u64,
	nullable: bool,
}

Rule_Info :: struct {
	name:       string,
	entry_pc:   i32,
	is_lexical: bool,
	is_silent:  bool,
	memo:       bool,
	first:      First_Set,
}

Entry_Capture :: struct {
	name:   string,
	offset: int,
}

Warning :: struct {
	message:           string,
	offset, line, col: int,
}

// Immutable compiled PEG program. All slices live in `arena`; call `destroy_program` to release.
Program :: struct {
	arena:      mem.Dynamic_Arena,
	alloc:      runtime.Allocator,
	insts:      []Inst,
	bytes:      string,
	classes:    []Char_Class,
	regexes:    []regex.Regex,
	keys:       []string,
	consts:     []Const_Val,
	rules:      []Rule_Info,
	captures:   []Entry_Capture,
	warnings:   []Warning,
	entry_rule: u16,
	skip_rule:  u16,
	skip_pc:    i32, // PC of compiled `%skip` repetition helper ending in `End`, or -1
	has_skip:   bool,
	has_memo:   bool,
}

Limits :: struct {
	max_steps:      u64,  // 0 = DEFAULT_MAX_STEPS
	max_depth:      int,  // 0 = DEFAULT_MAX_DEPTH
	max_events:     int,  // 0 = unlimited
	max_memo_bytes: int,  // 0 = DEFAULT_MEMO_BYTES, < 0 = disabled
	cancel:         ^u32, // optional atomic cancel flag; non-zero aborts with .Cancelled
}

Status :: enum u8 {
	Ok,
	No_Match,
	Steps_Limit,
	Depth_Limit,
	Events_Limit,
	Memory,
	Cancelled,
	Invalid_Rule,
}

Error :: struct {
	message:         string,
	offset, line, col: int,
	owned:           bool,
}

Run_Result :: struct {
	status:        Status,
	end_pos:       int,
	furthest_pos:  int,
	furthest_rule: u16,
	steps_used:    u64,
	// Cold failure diagnostic set at `furthest_pos`.
	expected_pcs:  [8]i32,
	expected_len:  u8,
	expected_eof:  bool,
	expected_more: bool,
}

// Direct-mapped packrat cache entry.
// `key` layout: bits[0:32] = pos, bits[32:42] = rule_id, bit[47] = has_events, bits[48:64] = gen.
@(private)
Memo_Entry :: struct {
	key:          u64,
	end_pos:      i32, // -1 on cached failure, >= 0 on cached match end
	ev_lo, ev_n:  u16, // slice into `Scratch.memo_events`
}
#assert(size_of(Memo_Entry) == 16)

@(private)
MEMO_HAS_EVENTS_BIT :: u64(1) << 47

@(private)
Call_Frame :: struct {
	ret_pc, start_pos, saved_suppress: i32,
	ev_start:                          u32,
	rule_id, prev_rule:                u16,
	memo_active, prev_in_skip:         bool,
}

#assert(MAX_RULES <= int(0x7FFF))
#assert(MAX_INSTS < int(max(u16)))

@(private)
CHOICE_IN_SKIP_BIT :: u16(0x8000)

@(private)
Choice_Frame :: struct {
	pos, suppress_depth:           i32,
	ev_len, cap_depth, call_depth: u32,
	alt_pc, cur_rule:              u16, // bit 15 of cur_rule encodes `in_skip`
}
#assert(size_of(Choice_Frame) == 24)

// Reusable per-worker execution scratch. Must not be shared concurrently across threads.
Scratch :: struct {
	alloc:         runtime.Allocator,
	calls:         [dynamic]Call_Frame,
	choices:       [dynamic]Choice_Frame,
	events:        [dynamic]Event,
	cap_stack:     [dynamic]u32,
	memo:          []Memo_Entry,
	memo_events:   [dynamic]Event,
	regex_scratch: regex.Scratch,
	memo_gen:      u16,
	initialized:   bool,
}

// Initializes `s` using `alloc`. Returns `false` if `alloc` is nil or regex scratch init fails.
@(require_results)
scratch_init :: proc(s: ^Scratch, alloc: runtime.Allocator) -> bool {
	if s == nil || alloc.procedure == nil { return false }
	rs, rerr := regex.scratch_make(alloc)
	if rerr.kind != .None { return false }
	s^ = Scratch{
		alloc         = alloc,
		calls         = make([dynamic]Call_Frame, 0, 0, alloc),
		choices       = make([dynamic]Choice_Frame, 0, 0, alloc),
		events        = make([dynamic]Event, 0, 0, alloc),
		cap_stack     = make([dynamic]u32, 0, 0, alloc),
		memo_events   = make([dynamic]Event, 0, 0, alloc),
		regex_scratch = rs,
		initialized   = true,
	}
	return true
}

// Releases all memory held by `s`. Safe to call on a zero-initialized or already destroyed `Scratch`.
scratch_destroy :: proc(s: ^Scratch) {
	if s == nil || !s.initialized { return }
	delete(s.calls)
	delete(s.choices)
	delete(s.events)
	delete(s.cap_stack)
	if len(s.memo) > 0 { delete(s.memo, s.alloc) }
	delete(s.memo_events)
	regex.scratch_destroy(&s.regex_scratch)
	s^ = {}
}

// Clears active execution buffers while keeping allocated capacity for zero-alloc reuse.
@(private)
scratch_reset :: proc(s: ^Scratch) {
	if s == nil || !s.initialized { return }
	clear(&s.calls)
	clear(&s.choices)
	clear(&s.events)
	clear(&s.cap_stack)
	clear(&s.memo_events)
	if len(s.memo) > 0 {
		s.memo_gen += 1
		if s.memo_gen == 0 { mem.zero_slice(s.memo); s.memo_gen = 1 }
	}
}

@(private = "file")
trim_buf :: proc(buf: ^[dynamic]$T, alloc: runtime.Allocator) {
	if cap(buf) > KEEP_BYTES / size_of(T) {
		delete(buf^)
		buf^ = make([dynamic]T, 0, 0, alloc)
	}
}

// Resets `s` and releases any dynamic buffer whose capacity exceeds `KEEP_BYTES`.
scratch_trim :: proc(s: ^Scratch) {
	if s == nil || !s.initialized { return }
	scratch_reset(s)
	trim_buf(&s.calls, s.alloc)
	trim_buf(&s.choices, s.alloc)
	trim_buf(&s.events, s.alloc)
	trim_buf(&s.cap_stack, s.alloc)
	trim_buf(&s.memo_events, s.alloc)
}

// Frees `p` and its backing arena. Safe to call with `nil`.
destroy_program :: proc(p: ^Program) {
	if p == nil { return }
	alloc := p.alloc
	mem.dynamic_arena_destroy(&p.arena)
	free(p, alloc)
}

// Releases any heap-allocated error message in `err`.
error_destroy :: proc(err: ^Error, alloc: runtime.Allocator) {
	if err == nil { return }
	if err.owned && len(err.message) > 0 { delete(err.message, alloc) }
	err.message = ""
	err.owned = false
}

// Looks up a compiled rule by name.
@(require_results)
find_rule :: proc "contextless" (p: ^Program, name: string) -> (u16, bool) {
	if p == nil { return 0, false }
	for r, idx in p.rules {
		if r.name == name { return u16(idx), true }
	}
	return 0, false
}

// Returns whether byte `b` can begin a match of `fs`.
@(require_results)
first_contains :: #force_inline proc "contextless" (fs: First_Set, b: u8) -> bool {
	return (fs.bits[b >> 6] & (u64(1) << (b & 63))) != 0
}

// Maps byte `offset` in `src` to 1-based `(line, col)` counting UTF-8 codepoints.
offset_to_line_col :: proc "contextless" (src: string, offset: int) -> (line, col: int) {
	line, col = 1, 1
	end := min(max(offset, 0), len(src))
	for i := 0; i < end; i += 1 {
		b := src[i]
		if b == '\n' {
			line += 1
			col = 1
		} else if (b & 0xc0) != 0x80 {
			col += 1
		}
	}
	return line, col
}

// Parses a PEG `:bool` coerced text (ASCII case-insensitive true/false/on/off/yes/no).
@(require_results)
coerce_bool :: proc "contextless" (text: string) -> (val: bool, ok: bool) {
	switch {
	case spell.ascii_eq_fold(text, "true"), spell.ascii_eq_fold(text, "on"), spell.ascii_eq_fold(text, "yes"):
		return true, true
	case spell.ascii_eq_fold(text, "false"), spell.ascii_eq_fold(text, "off"), spell.ascii_eq_fold(text, "no"):
		return false, true
	}
	return false, false
}

// Validates `text` against `kind`. Returns `false` if coercion should fail and backtrack.
@(require_results)
coerce_valid :: proc "contextless" (text: string, kind: Coerce_Kind) -> bool {
	switch kind {
	case .None, .Str: return true
	case .Bool:       _, ok := coerce_bool(text); return ok
	case .Null:
		return spell.ascii_eq_fold(text, "null") || spell.ascii_eq_fold(text, "nil") || spell.ascii_eq_fold(text, "none") || text == "~"
	case .Int, .Float:
		s := text
		if len(s) == 0 { return false }
		if s[0] == '+' {
			s = s[1:]
			if len(s) == 0 || s[0] == '-' || s[0] == '+' { return false }
		}
		num, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
		if !ok || num.kind == .Wide { return false }
		return (num.kind == .Int || num.kind == .Uint) if kind == .Int else true
	}
	return false
}

@(private = "file")
fmt_buf_str :: proc "contextless" (buf: []u8, n: ^int, s: string) -> bool {
	if len(s) > len(buf) - n^ { return false }
	copy(buf[n^:], s)
	n^ += len(s)
	return true
}

@(private = "file")
fmt_buf_byte :: proc "contextless" (buf: []u8, n: ^int, b: u8) -> bool {
	if n^ >= len(buf) { return false }
	buf[n^] = b
	n^ += 1
	return true
}

@(private = "file")
fmt_escaped_byte :: proc "contextless" (buf: []u8, n: ^int, b: u8) -> bool {
	switch b {
	case '\n': return fmt_buf_str(buf, n, `\n`)
	case '\r': return fmt_buf_str(buf, n, `\r`)
	case '\t': return fmt_buf_str(buf, n, `\t`)
	case '\'': return fmt_buf_str(buf, n, `\'`)
	case '\\': return fmt_buf_str(buf, n, `\\`)
	}
	if b >= 0x20 && b < 0x7f { return fmt_buf_byte(buf, n, b) }
	hex := "0123456789abcdef"
	tmp := [4]u8{'\\', 'x', hex[b >> 4], hex[b & 0xf]}
	return fmt_buf_str(buf, n, string(tmp[:]))
}

@(private = "file")
format_expected_pc :: proc "contextless" (tmp: []u8, p: ^Program, pc: i32) -> (string, bool) {
	if p == nil || pc < 0 || int(pc) >= len(p.insts) { return "", false }
	inst := p.insts[pc]
	n := 0
	#partial switch inst.op {
	case .Test_Char:
		if int(pc) + 2 < len(p.insts) && p.insts[pc + 1].op == .Choice {
			q := int(pc) + 2
			for q < len(p.insts) && (p.insts[q].op == .Cap_Start || p.insts[q].op == .Emit) { q += 1 }
			if q < len(p.insts) && p.insts[q].op == .Span {
				sp := p.insts[q]
				lo := int(sp.a)
				if lo >= 0 && lo < len(p.bytes) && p.bytes[lo] == u8(inst.a) {
					return format_expected_pc(tmp, p, i32(q))
				}
			}
		}
		if !fmt_buf_byte(tmp, &n, '\'') || !fmt_escaped_byte(tmp, &n, u8(inst.a)) || !fmt_buf_byte(tmp, &n, '\'') { return "", false }
		return string(tmp[:n]), true
	case .Char:
		if !fmt_buf_byte(tmp, &n, '\'') || !fmt_escaped_byte(tmp, &n, u8(inst.a)) || !fmt_buf_byte(tmp, &n, '\'') { return "", false }
		return string(tmp[:n]), true
	case .Span:
		lo := int(inst.a)
		hi := lo + int(inst.b)
		if lo < 0 || hi > len(p.bytes) || hi <= lo { return "", false }
		s := p.bytes[lo:hi]
		if !fmt_buf_byte(tmp, &n, '\'') { return "", false }
		lim := min(len(s), 24)
		for i in 0 ..< lim {
			if !fmt_escaped_byte(tmp, &n, s[i]) { break }
		}
		if len(s) > lim { _ = fmt_buf_str(tmp, &n, "...") }
		if !fmt_buf_byte(tmp, &n, '\'') { return "", false }
		return string(tmp[:n]), true
	case .Class, .Span_Class, .Test_Class:
		cid := int(inst.a)
		if cid < 0 || cid >= len(p.classes) { return "", false }
		raw := p.classes[cid].raw
		return raw if len(raw) > 0 else "character class", true
	case .Any:
		return "any character", true
	case .Regex:
		return "pattern", true
	}
	return "", false
}

// Formats the expected terminals recorded in `res` at `res.furthest_pos` into `buf` without allocating.
@(cold)
format_expected :: proc "contextless" (buf: []u8, p: ^Program, res: Run_Result) -> string {
	if p == nil || len(buf) == 0 { return "" }
	if res.expected_len == 0 && !res.expected_eof { return "" }
	items_buf: [9][64]u8
	items: [9]string
	count := 0
	more := res.expected_more
	lim := min(int(res.expected_len), len(res.expected_pcs))
	for i in 0 ..< lim {
		s, ok := format_expected_pc(items_buf[count][:], p, res.expected_pcs[i])
		if !ok || len(s) == 0 { continue }
		dup := false
		for j in 0 ..< count {
			if items[j] == s { dup = true; break }
		}
		if dup { continue }
		items[count] = s
		count += 1
	}
	if res.expected_eof {
		if count < len(items) {
			items[count] = "end of input"
			count += 1
		} else {
			more = true
		}
	}
	if count == 0 { return "" }
	n := 0
	for i in 0 ..< count {
		if i > 0 {
			sep: string
			if more {
				sep = ", "
			} else if count == 2 {
				sep = " or "
			} else if i == count - 1 {
				sep = ", or "
			} else {
				sep = ", "
			}
			if !fmt_buf_str(buf, &n, sep) { break }
		}
		if !fmt_buf_str(buf, &n, items[i]) { break }
	}
	if more {
		_ = fmt_buf_str(buf, &n, ", ...")
	}
	return string(buf[:n])
}
