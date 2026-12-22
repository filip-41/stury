// Core schema `Checker` state, lifecycle, regex/budget helpers, frame/tracker stack, and scalar leaf evaluation.
package check

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
CHECKER_CAPS :: hook.Capabilities{.Skips, .Expects}

@(private)
MAX_HELD_CAPTURES :: 16

// Sub-checkers nest natively, one stack frame of a `Checker` and its walk per level, so a deeper nesting of held
// values is refused with `.Exceeded` rather than run out of stack.
@(private)
MAX_SUB_LEVEL :: 32

@(private)
Frame :: struct {
	owner:          ^Record,
	parent_b:       u64,
	block_start:    ^Record,
	seen_mask:      u64,
	seen_wide:      []u64,
	count:          u64,
	open_at:        u64,
	key_name:       string,
	run_start:      i32,
	tracker_idx:    i16,
	flags:          Frame_Flags,
}

@(private)
Frame_Flag :: enum u8 {
	Is_Object,
	Is_Factored,
	Is_Choice,
	Is_Group_Array,
	In_Seq,
	Has_Key,
	Key_Owned,
	Has_Tracker,
	Count_Keys,
	Saved_Failed,
	Wide,
	Xml_Check,
	Has_Xml_Ns,
}

@(private)
Frame_Flags :: bit_set[Frame_Flag;u16]

#assert(size_of(rawptr) != 8 || size_of(Frame) == 88)

// Frames the close and key fast paths leave to the cold paths. `Wide` is set with `seen_wide`.
@(private)
CLOSE_COLD :: Frame_Flags{.Is_Factored, .Is_Group_Array, .Is_Choice, .Key_Owned, .Has_Tracker, .Wide, .Xml_Check, .Has_Xml_Ns}
@(private)
KEY_COLD :: Frame_Flags{.Is_Factored, .Is_Group_Array, .Key_Owned, .Xml_Check}

@(private)
flag_if :: #force_inline proc "contextless" (cond: bool, flag: Frame_Flag) -> Frame_Flags {
	return {flag} if cond else {}
}

@(private = "file")
Key_Tracker :: struct {
	small_n:    int,
	hash_shift: int,
	seed:       u64,
	small:      [16]string,
	hashes:     []u64,
	names:   [dynamic]string,
	owned:   [dynamic]string,
	table:   map[string]int,
}

@(private)
Bin_Mode :: enum u8 {
	Text,
	Binary,
	Binary_Typed,
}

@(private)
Choice_Mode :: enum u8 {
	Default,
	All_Arms,
	Best_Match,
}

// No padding between fields: Odin zeroes a `Checker = ---` local whose fields leave a gap. The fields the hook reads per
// token come first.
@(private)
ARR_UNIQ_IN_USE :: u8(64) // Bit 6 of `arr_uniq_n` (the inline-unique count never exceeds 32); packing it there keeps the run gapless.

Checker :: struct {
	plan:              ^Plan,
	frames:            []Frame,
	sp:                int,
	nf:                int,
	capture_depth:     int,
	direct:            bool,
	skip_end:          bool,
	failed:            bool,
	bin_mode:          Bin_Mode,
	judge_dups:        bool,
	hash_track:        bool,
	dups:              tape.Duplicates,
	fatal:             Error_Kind,
	quiet:             bool,
	xml_ext_owned:     bool,
	in_doc_group:      bool,
	on_doc:            bool,
	no_factor:         bool,
	need_reread:       bool,
	reread_runs:       bool,
	buffering_choice:  bool,
	dup_hit:           bool,
	first_recorded:    bool,
	frames_heap:       bool,
	owns_pool:         bool,
	tracker_dups:      bit_field u8 {
		tracker0_used: bool | 1,
		dups_explicit: bool | 1,
		skip_val_dups: bool | 1,
	},
	arr_uniq_n:        u8,
	choice_sink_fo:    i8,
	choice_mode:       Choice_Mode,
	expected:          ^hook.Expected_Memo,
	src:               []u8,
	format:            ^tape.Format,
	xml_ext:           ^tape.Doc_Ext,
	sink:              ^Sink,
	sink_from:         int,
	allocator:         runtime.Allocator,
	scratch:           runtime.Allocator,
	mem_budget:        ^hook.Memory_Budget,
	budget:            tape.Budget,
	steps_used:        u64,
	nodes_seen:        u64,
	dup_at:            u64,
	seed:              u64,
	first_err:         Check_Error,
	first_arena:       ^mem.Dynamic_Arena,
	free_choice_sink:  ^Sink,
	pool:              ^Pool,
	choice_depth:      int,
	trackers:          [dynamic]Key_Tracker,
	tracked:           int,
	parent:            ^Checker,
	parent_owner:      ^Record,
	parent_inst_owner: ^Record,
	parent_extra:      []tape.Step,
	nest_depth:        int,
	sub_level:         int,
	at_bias:           u64,
	subwalk_fn:        proc(src: []u8, opts: tape.Options, sub: ^Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, target: rawptr) -> (u64, tape.Error, bool),
	subwalk_target:    rawptr,
	ctx:               ^runtime.Context,
	verdicts:          ^Verdict_Memo,
	xml_state:         ^Xml_State,
	sql_state:         ^Sql_State,
	is_xml:            bool,
	has_attr_facts:    bool,
	xml_active:        bool,
	sql_active:        bool,
	skip_formats:      rules.String_Formats,
	arr_uniq_slots:    [64]u8,
	arr_uniq_spells:   [32]u16,
	arr_uniq_strs:     [32]string,
	frames_buf:        [16]Frame,
	factored_buf:      [INLINE_FACTORED]Factored_Open,
	tracker0:          Key_Tracker,
	protocol:          hook.Protocol(CHECKER_CAPS, hook.Unused, hook.Unused, hook.Unused),
	// Set while a stopped check reads its input again only to learn whether a key repeats, for `check_stream`.
	repeat_probe:      ^Repeat_Probe,
}

Refusing_Checker :: struct {
	checker:   Checker,
	open_keys: hook.Open_Keys,
	spent:     b64,
	skip:      hook.Skip_Gate,
	protocol:  hook.Protocol({}, hook.Unused, hook.Unused, hook.Unused),
}

@(private)
can_direct :: #force_inline proc "contextless" (h: ^Checker) -> bool {
	return h.capture_depth == 0 && h.budget.nodes == 0 && h.budget.depth == 0 && !h.xml_active && !h.sql_active
}

@(private = "file")
untracked_ptr :: #force_inline proc "contextless" (p: ^$T) -> ^T {
	return (^T)(uintptr(p))
}

@(private)
init_check_scratch :: #force_inline proc(rb: ^hook.Read_Budget, t_opts: tape.Options, allocator: runtime.Allocator) -> (scratch: runtime.Allocator, mem_b: ^hook.Memory_Budget) {
	if t_opts.budget.memory > 0 {
		rb^ = {}
		_, scratch = hook.read_budget(untracked_ptr(rb), t_opts, allocator)
		return scratch, untracked_ptr(&rb.main)
	}
	return t_opts.scratch if t_opts.scratch.procedure != nil else allocator, nil
}

@(private, rodata)
DEAD_RECORD := Record{word = NO_KEY, kind = .End}

// Initializes `h` without zeroing `frames_buf`, `factored_buf`, or `first_err`.
@(private)
checker_start :: #force_inline proc(h: ^Checker, plan: ^Plan, src: []u8, format: ^tape.Format, opts: Options, sink: ^Sink, expected: ^hook.Expected_Memo, allocator, scratch: runtime.Allocator, mem_budget: ^hook.Memory_Budget, ctx: ^runtime.Context) -> hook.Regs {
	h.expected, h.plan, h.src, h.format = expected, plan, src, format
	h.xml_ext, h.xml_ext_owned, h.xml_state, h.sql_state, h.free_choice_sink = nil, false, nil, nil, nil
	h.bin_mode = .Text
	if format != nil && .Binary in format.caps {
		h.bin_mode = .Binary_Typed if .Binary_Typed_Numbers in format.caps else .Binary
	}
	h.is_xml = format != nil && format.id == tape.FORMAT_ID_XML
	h.has_attr_facts = format != nil && .Attribute in format.facts
	h.xml_active = h.has_attr_facts && (plan.has_attrs || (h.is_xml && plan.has_xml_rules))
	h.sql_active = len(plan.sql_checks) > 0
	h.direct = opts.budget.nodes == 0 && opts.budget.depth == 0 && !h.xml_active && !h.sql_active
	h.sink, h.sink_from = sink, len(sink.entries) if sink != nil else 0
	h.allocator, h.scratch, h.mem_budget, h.budget = allocator, scratch, mem_budget, opts.budget
	h.steps_used, h.nodes_seen = 0, 0
	h.seed = opts.seed
	dups := opts.dups if opts.dups != .Default else (format.dups if format != nil else .Last)
	h.dups = .Last if dups == .All else dups
	h.judge_dups, h.hash_track, h.in_doc_group, h.on_doc, h.no_factor, h.quiet, h.failed = false, false, false, false, false, false, false
	h.fatal, h.need_reread, h.reread_runs = .None, false, false
	choice_mode := Choice_Mode.Default
	if opts.arm_errors {
		choice_mode = .All_Arms
	} else if opts.best_match && sink != nil {
		choice_mode = .Best_Match
	}
	h.buffering_choice, h.choice_sink_fo, h.choice_mode, h.skip_formats = false, -1, choice_mode, opts.skip_formats
	h.dup_hit, h.dup_at = false, tape.NO_BYTE
	h.first_arena, h.first_recorded = nil, false
	h.frames, h.frames_heap, h.sp = h.frames_buf[:], false, 0
	h.pool, h.owns_pool, h.nf, h.choice_depth, h.skip_end, h.capture_depth = nil, false, 0, 0, false, 0
	h.trackers = {}
	h.trackers.allocator = scratch
	h.tracked, h.tracker_dups, h.arr_uniq_n = 0, {dups_explicit = opts.dups != .Default}, 0
	h.parent, h.parent_owner, h.parent_inst_owner, h.parent_extra = nil, nil, nil, nil
	h.nest_depth, h.sub_level, h.at_bias, h.subwalk_fn, h.subwalk_target, h.ctx, h.verdicts, h.repeat_probe = 0, 0, 0, nil, nil, ctx, nil, nil
	return {b = u64(uintptr(plan.root))}
}

@(private)
checker_cleanup :: #force_inline proc(h: ^Checker) {
	if h.capture_depth == 0 && h.sp == 0 && h.nf == 0 && !arr_uniq_active(h) && !h.frames_heap && !h.tracker_dups.tracker0_used && len(h.trackers) == 0 && !h.owns_pool && !h.xml_ext_owned && h.first_arena == nil && h.free_choice_sink == nil && h.xml_state == nil && h.sql_state == nil {
		return
	}
	checker_cleanup_slow(h)
}

@(private = "file")
tracker_drop_owned :: proc(tr: ^Key_Tracker, scratch: runtime.Allocator) {
	for nm in tr.owned {
		delete(nm, scratch)
	}
}

@(private = "file")
destroy_tracker :: proc(tr: ^Key_Tracker, scratch: runtime.Allocator) {
	tracker_drop_owned(tr, scratch)
	delete(tr.owned)
	delete(tr.names)
	delete(tr.table)
	delete(tr.hashes, scratch)
}

@(private = "file", cold)
checker_cleanup_slow :: #force_no_inline proc(h: ^Checker) {
	for h.capture_depth > 0 {
		capture_abort(h)
	}
	if h.xml_state != nil { xml_state_destroy(h) }
	if h.sql_state != nil { sql_state_destroy(h) }
	for h.nf > 0 {
		h.nf -= 1
		factored_cleanup(h, factored_at(h, h.nf))
	}
	if h.free_choice_sink != nil {
		if h.free_choice_sink.arena_ready { sink_destroy(h.free_choice_sink) }
		free(h.free_choice_sink, h.scratch)
		h.free_choice_sink = nil
	}
	h.arr_uniq_n = 0
	for i in 0 ..< h.sp {
		if .Key_Owned in h.frames[i].flags {
			delete(h.frames[i].key_name, h.scratch)
			h.frames[i].flags -= {.Key_Owned}
		}
		if len(h.frames[i].seen_wide) > 0 {
			delete(h.frames[i].seen_wide, h.scratch)
			h.frames[i].seen_wide = nil
		}
	}
	if h.frames_heap {
		delete(h.frames, h.scratch)
		h.frames_heap = false
	}
	if h.tracker_dups.tracker0_used {
		destroy_tracker(&h.tracker0, h.scratch)
		h.tracker_dups.tracker0_used = false
	}
	for &tr in h.trackers {
		destroy_tracker(&tr, h.scratch)
	}
	delete(h.trackers)
	if h.owns_pool && h.pool != nil {
		pool_destroy(h.pool)
		free(h.pool, h.scratch)
		h.pool, h.owns_pool = nil, false
	}
	if h.xml_ext_owned && h.xml_ext != nil {
		tape.destroy_ext(h.xml_ext, h.scratch)
		h.xml_ext, h.xml_ext_owned = nil, false
	}
	destroy_first_arena(h)
}

@(private = "file")
REGEX_STACK_ROOM :: 2048

@(private = "file")
init_regex_scratch :: proc(h: ^Checker, re: ^regex.Regex, room: []u8, sa: ^hook.Spill_Arena) -> (sc: regex.Scratch, ok: bool) {
	ready_automaton(h.plan, re)
	hook.spill_arena_init(sa, room, h.scratch)
	merr: regex.Error
	sc, merr = regex.scratch_make(hook.spill_allocator(sa))
	if merr.kind != .None {
		h.fatal = .No_Memory
		return {}, false
	}
	return sc, true
}

@(private)
run_regex_search :: proc(h: ^Checker, re: ^regex.Regex, text: string) -> (found: bool, ok: bool) {
	room: [REGEX_STACK_ROOM]u8 = ---
	sa: hook.Spill_Arena = ---
	sc, init_ok := init_regex_scratch(h, re, room[:], &sa)
	if !init_ok { return false, false }
	defer regex.scratch_destroy(&sc)
	f, serr := regex.search(re, text, 0, nil, &sc, remaining_steps(h))
	charge_steps(h, sc.spent)
	if serr.kind != .None {
		h.fatal = .Exceeded if serr.kind == .Steps else .No_Memory
		return false, false
	}
	if h.fatal != .None { return false, false }
	return f, true
}

@(private)
run_judge_string :: proc(h: ^Checker, l: ^rules.Leaf, text: string) -> (fails: rules.Failures, ok: bool) {
	sc_ptr: ^regex.Scratch
	room: [REGEX_STACK_ROOM]u8 = ---
	sa: hook.Spill_Arena = ---
	sc: regex.Scratch
	if l.pattern != nil {
		init_ok: bool
		sc, init_ok = init_regex_scratch(h, l.pattern, room[:], &sa)
		if !init_ok { return {}, false }
		sc_ptr = &sc
	}
	defer if sc_ptr != nil {
		regex.scratch_destroy(sc_ptr)
	}
	sf: rules.Failures
	rerr: regex.Error
	if l.formats != {} && (l.formats & h.skip_formats) != {} {
		sf, rerr = rules.judge_string_skip(l, text, sc_ptr, remaining_steps(h), h.scratch, h.skip_formats)
	} else {
		sf, rerr = rules.judge_string(l, text, sc_ptr, remaining_steps(h), h.scratch)
	}
	if sc_ptr != nil { charge_steps(h, sc.spent) }
	if rerr.kind != .None {
		h.fatal = .Exceeded if rerr.kind == .Steps else .No_Memory
		return {}, false
	}
	if h.fatal != .None { return {}, false }
	if .No_Memory in sf {
		h.fatal = .No_Memory
		return {}, false
	}
	return sf, true
}

@(private = "file")
remaining_steps :: #force_inline proc "contextless" (h: ^Checker) -> u64 {
	if h.budget.steps == 0 { return 0 }
	return 1 if h.steps_used >= h.budget.steps else h.budget.steps - h.steps_used
}

@(private)
charge_steps :: #force_inline proc "contextless" (h: ^Checker, n: u64) {
	if h.budget.steps == 0 { return }
	h.steps_used += n
	if h.steps_used > h.budget.steps { h.fatal = .Exceeded }
}

@(private)
charge_step_one :: #force_inline proc "contextless" (h: ^Checker) -> bool {
	if h.budget.steps == 0 { return true }
	h.steps_used += 1
	if h.steps_used > h.budget.steps {
		h.fatal = .Exceeded
		return false
	}
	return true
}

// Frame stack, seen bitmasks, and trackers.

@(private)
frame_push_slot :: #force_inline proc "contextless" (h: ^Checker) -> ^Frame #no_bounds_check {
	if h.sp == len(h.frames) && !frame_grow(h) { return nil }
	f := &h.frames[h.sp]
	h.sp += 1
	return f
}

@(private = "file", cold)
frame_grow :: #force_no_inline proc "contextless" (h: ^Checker) -> bool {
	context = h.ctx^
	grown, err := make([]Frame, max(64, len(h.frames) * 2), h.scratch)
	if err != nil {
		h.fatal = .No_Memory
		return false
	}
	copy(grown, h.frames[:h.sp])
	if h.frames_heap { delete(h.frames, h.scratch) }
	h.frames, h.frames_heap = grown, true
	return true
}

@(private)
frame_mark_seen :: #force_inline proc "contextless" (h: ^Checker, f: ^Frame, idx: i32) -> (was_seen: bool, ok: bool) #no_bounds_check {
	if f.owner.members_u16 <= 64 {
		bit := u64(1) << uint(idx)
		if (f.seen_mask & bit) != 0 { return true, true }
		f.seen_mask |= bit
		return false, true
	}
	return frame_mark_seen_wide(h, f, idx)
}

@(private = "file", cold)
frame_mark_seen_wide :: #force_no_inline proc "contextless" (h: ^Checker, f: ^Frame, idx: i32) -> (was_seen: bool, ok: bool) #no_bounds_check {
	context = h.ctx^
	if len(f.seen_wide) == 0 {
		buf, err := make([]u64, (int(h.plan.meta[f.owner.meta].members) + 63) / 64, h.scratch)
		if err != nil {
			h.fatal = .No_Memory
			return false, false
		}
		f.seen_wide = buf
		f.flags += {.Wide}
	}
	w, bit := idx >> 6, u64(1) << uint(idx & 63)
	if (f.seen_wide[w] & bit) != 0 { return true, true }
	f.seen_wide[w] |= bit
	return false, true
}

@(private)
frame_is_seen :: #force_inline proc "contextless" (f: ^Frame, idx: i32) -> bool #no_bounds_check {
	if idx < 0 { return false }
	if len(f.seen_wide) == 0 { return idx < 64 && (f.seen_mask & (u64(1) << uint(idx))) != 0 }
	w := int(idx >> 6)
	return w < len(f.seen_wide) && (f.seen_wide[w] & (u64(1) << uint(idx & 63))) != 0
}

@(private)
tracker_at :: #force_inline proc "contextless" (h: ^Checker, idx: int) -> ^Key_Tracker #no_bounds_check {
	return &h.tracker0 if idx == 0 else &h.trackers[idx - 1]
}

@(private = "file")
reset_tracker :: proc(tr: ^Key_Tracker, scratch: runtime.Allocator) {
	tr.small_n = 0
	tr.hash_shift = 0
	tracker_drop_owned(tr, scratch)
	clear(&tr.owned)
	clear(&tr.names)
	clear(&tr.table)
	if len(tr.hashes) > 256 {
		delete(tr.hashes, scratch)
		tr.hashes = nil
	}
}

@(private)
open_tracker :: proc(h: ^Checker) -> int {
	idx := h.tracked
	if idx == 0 {
		if !h.tracker_dups.tracker0_used {
			h.tracker0 = {}
			h.tracker0.names.allocator, h.tracker0.owned.allocator, h.tracker0.table.allocator = h.scratch, h.scratch, h.scratch
			h.tracker_dups.tracker0_used = true
		} else {
			reset_tracker(&h.tracker0, h.scratch)
		}
		h.tracker0.seed = h.seed
		h.tracked = 1
		return 0
	}
	if heap_idx := idx - 1; heap_idx == len(h.trackers) {
		tr: Key_Tracker
		tr.names.allocator, tr.owned.allocator, tr.table.allocator = h.scratch, h.scratch, h.scratch
		tr.seed = h.seed
		if _, err := append(&h.trackers, tr); err != nil { return -1 }
	} else {
		reset_tracker(&h.trackers[heap_idx], h.scratch)
		h.trackers[heap_idx].seed = h.seed
	}
	h.tracked += 1
	return idx
}

@(private)
close_tracker :: proc(h: ^Checker) {
	if h.tracked > 0 { h.tracked -= 1 }
}

@(private)
arr_uniq_active :: #force_inline proc "contextless" (h: ^Checker) -> bool {
	return h.arr_uniq_n & ARR_UNIQ_IN_USE != 0
}

// Fibonacci hashing indexes the table (`hash_shift` tracks the table size): the top bits of the product
// depend on every hash bit through the carries, where the low bits ignore keys differing only in late
// bytes (`extra599999`) and would cluster every probe.
@(private = "file")
tracker_hash_at :: #force_inline proc "contextless" (stored: u64, shift: int) -> u64 {
	return (stored * 0x9E3779B97F4A7C15) >> uint(shift)
}

@(private = "file")
tracker_slot_put :: #force_inline proc "contextless" (table: []u64, shift: int, stored: u64) #no_bounds_check {
	mask := u64(len(table) - 1)
	at := tracker_hash_at(stored, shift)
	for table[at] != 0 { at = (at + 1) & mask }
	table[at] = stored
}

@(private)
tracker_has :: proc(tr: ^Key_Tracker, name: string) -> bool #no_bounds_check {
	if len(tr.names) > 0 {
		_, ok := tr.table[name]
		return ok
	}
	if tr.hash_shift != 0 {
		hv := member_hash64(name, tr.seed)
		stored := hv if hv != 0 else 1
		mask := u64(len(tr.hashes) - 1)
		at := tracker_hash_at(stored, tr.hash_shift)
		for {
			slot := tr.hashes[at]
			if slot == 0 { return false }
			if slot == stored { return true }
			at = (at + 1) & mask
		}
	}
	for i in 0 ..< tr.small_n {
		if tr.small[i] == name { return true }
	}
	return false
}

// Past the inline strings a tracker keeps only 64-bit key hashes in an open-addressed table (`small_n`
// counts them) when `hash_track` is set and `judge_dups` is not; otherwise it keeps the exact names.
// Hash tracking is enabled only where a duplicate hit is adjudicated exactly afterwards (a `build_last`
// document or the `.First` re-read), because a hash hit on distinct keys is indistinguishable from a
// repeat until then — without such a path the exact names stay, so a hit means a true duplicate.
@(private = "file")
tracker_hash_spill :: proc(h: ^Checker, tr: ^Key_Tracker) -> bool #no_bounds_check {
	context = h.ctx^
	table := tr.hashes
	if len(table) > 0 {
		runtime.mem_zero(raw_data(table), len(table) * size_of(u64))
		tr.hash_shift = 64 - int(intrinsics.count_trailing_zeros(uint(len(table))))
	} else {
		err: runtime.Allocator_Error
		table, err = make([]u64, 64, h.scratch)
		if err != nil { return false }
		tr.hashes = table
		tr.hash_shift = 58
	}
	for name in tr.small[:tr.small_n] {
		hv := member_hash64(name, tr.seed)
		tracker_slot_put(table, tr.hash_shift, hv if hv != 0 else 1)
	}
	tracker_drop_owned(tr, h.scratch)
	clear(&tr.owned)
	return true
}

@(private = "file")
tracker_hash_add :: proc(h: ^Checker, tr: ^Key_Tracker, hv: u64) -> bool #no_bounds_check {
	context = h.ctx^
	if (tr.small_n + 1) * 4 > len(tr.hashes) * 3 {
		grown, err := make([]u64, len(tr.hashes) * 2, h.scratch)
		if err != nil { return false }
		shift := tr.hash_shift - 1
		for slot in tr.hashes {
			if slot == 0 { continue }
			tracker_slot_put(grown, shift, slot)
		}
		delete(tr.hashes, h.scratch)
		tr.hashes = grown
		tr.hash_shift = shift
	}
	tracker_slot_put(tr.hashes, tr.hash_shift, hv if hv != 0 else 1)
	tr.small_n += 1
	return true
}

@(private)
tracker_add :: proc(h: ^Checker, tr: ^Key_Tracker, name: string, need_clone: bool) -> bool #no_bounds_check {
	if tr.hash_shift != 0 { return tracker_hash_add(h, tr, member_hash64(name, tr.seed)) }
	if len(tr.names) == 0 && tr.small_n == len(tr.small) && !h.judge_dups && h.hash_track {
		if !tracker_hash_spill(h, tr) { return false }
		return tracker_hash_add(h, tr, member_hash64(name, tr.seed))
	}
	stored := name
	if need_clone {
		cp, err := strings.clone(name, h.scratch)
		if err != nil { return false }
		if _, oerr := append(&tr.owned, cp); oerr != nil {
			delete(cp, h.scratch)
			return false
		}
		stored = cp
	}
	if len(tr.names) == 0 && tr.small_n < len(tr.small) {
		tr.small[tr.small_n] = stored
		tr.small_n += 1
		return true
	}
	spill := len(tr.names) == 0
	if spill {
		if _, rerr := append(&tr.names, ..tr.small[:tr.small_n]); rerr != nil { return false }
	}
	if _, aerr := append(&tr.names, stored); aerr != nil { return false }
	// A map grows once it is three quarters full, so with room reserved here the stores below cannot allocate.
	if need := len(tr.names); need > cap(tr.table) * 3 / 4 {
		if reserve(&tr.table, 2 * need) != nil { return false }
	}
	if spill {
		for nm, i in tr.names[:len(tr.names) - 1] { tr.table[nm] = i }
	}
	tr.table[stored] = len(tr.names) - 1
	return true
}

