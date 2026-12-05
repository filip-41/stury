// Core schema `Checker` state, lifecycle, regex/budget helpers, frame/tracker stack, and scalar leaf evaluation.
package check

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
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

@(private)
Key_Tracker :: struct {
	small_n: int,
	small:   [16]string,
	names:   [dynamic]string,
	owned:   [dynamic]string,
	table:   map[string]int,
}

// No padding between fields: Odin zeroes a `Checker = ---` local whose fields leave a gap. The fields the hook reads per
// token come first.
Checker :: struct {
	plan:              ^Plan,
	frames:            []Frame,
	sp:                int,
	nf:                int,
	capture_depth:     int,
	direct:            bool,
	skip_end:          bool,
	failed:            bool,
	is_binary:         bool,
	judge_dups:        bool,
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
	tracker0_used:     bool,
	arr_uniq_in_use:   bool,
	arr_uniq_n:        u8,
	choice_sink_fo:    i8,
	arm_errors:        bool,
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
	first_err:         Check_Error,
	first_arena:       ^mem.Dynamic_Arena,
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
	subwalk_fn:        proc(src: []u8, opts: tape.Options, sub: ^Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool),
	ctx:               ^runtime.Context,
	verdicts:          ^Verdict_Memo,
	xml_state:         ^Xml_State,
	is_xml:            bool,
	has_attr_facts:    bool,
	xml_active:        bool,
	_xml_pad:          [5]u8, // explicit padding: Odin zeroes `h: Checker = ---` via `bzero` if implicit padding exists!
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
	held:      hook.Regs,
	spent:     b64,
	nest_open: int,
	nest:      Refusing_Nest,
	protocol:  hook.Protocol({}, hook.Unused, hook.Unused, hook.Unused),
}

// What the checker skipped, which `refusing_hook` keeps from it.
@(private)
Refusing_Nest :: enum u8 { None, Skip, Pass, Rest }

@(private, rodata)
DEAD_RECORD := Record{word = NO_KEY, kind = .End}

// Initializes `h` without zeroing `frames_buf`, `factored_buf`, or `first_err`.
@(private)
checker_start :: #force_inline proc(h: ^Checker, plan: ^Plan, src: []u8, format: ^tape.Format, opts: Options, sink: ^Sink, expected: ^hook.Expected_Memo, allocator, scratch: runtime.Allocator, mem_budget: ^hook.Memory_Budget, ctx: ^runtime.Context) -> hook.Regs {
	h.expected, h.plan, h.src, h.format = expected, plan, src, format
	h.xml_ext, h.xml_ext_owned, h.xml_state = nil, false, nil
	h.is_binary = format != nil && .Binary in format.caps
	h.is_xml = format != nil && format.id == tape.FORMAT_ID_XML
	h.has_attr_facts = format != nil && .Attribute in format.facts
	h.xml_active = h.has_attr_facts && (plan.has_attrs || (h.is_xml && len(plan.target_ns) > 0))
	h.direct = opts.budget.nodes == 0 && !h.xml_active
	h.sink, h.sink_from = sink, len(sink.entries) if sink != nil else 0
	h.allocator, h.scratch, h.mem_budget, h.budget = allocator, scratch, mem_budget, opts.budget
	h.steps_used, h.nodes_seen = 0, 0
	dups := opts.dups if opts.dups != .Default else (format.dups if format != nil else .Last)
	h.dups = .Last if dups == .All else dups
	h.judge_dups, h.in_doc_group, h.on_doc, h.no_factor, h.quiet, h.failed = false, false, false, false, false, false
	h.fatal, h.need_reread, h.reread_runs = .None, false, false
	h.buffering_choice, h.choice_sink_fo, h.arm_errors = false, -1, opts.arm_errors
	h.dup_hit, h.dup_at = false, tape.NO_BYTE
	h.first_arena, h.first_recorded = nil, false
	h.frames, h.frames_heap, h.sp = h.frames_buf[:], false, 0
	h.pool, h.owns_pool, h.nf, h.choice_depth, h.skip_end, h.capture_depth = nil, false, 0, 0, false, 0
	h.trackers = {}
	h.trackers.allocator = scratch
	h.tracked, h.tracker0_used, h.arr_uniq_in_use = 0, false, false
	h.parent, h.parent_owner, h.parent_inst_owner, h.parent_extra = nil, nil, nil, nil
	h.nest_depth, h.sub_level, h.at_bias, h.subwalk_fn, h.ctx, h.verdicts, h.repeat_probe = 0, 0, 0, nil, ctx, nil, nil
	return {b = u64(uintptr(plan.root))}
}

@(private)
checker_cleanup :: #force_inline proc(h: ^Checker) {
	if h.capture_depth == 0 && h.sp == 0 && h.nf == 0 && !h.arr_uniq_in_use && !h.frames_heap && !h.tracker0_used && len(h.trackers) == 0 && !h.owns_pool && !h.xml_ext_owned && h.first_arena == nil && h.xml_state == nil {
		return
	}
	checker_cleanup_slow(h)
}

@(private = "file")
destroy_tracker :: proc(tr: ^Key_Tracker, scratch: runtime.Allocator) {
	for nm in tr.owned {
		delete(nm, scratch)
	}
	delete(tr.owned)
	delete(tr.names)
	delete(tr.table)
}

@(private = "file", cold)
checker_cleanup_slow :: #force_no_inline proc(h: ^Checker) {
	for h.capture_depth > 0 {
		capture_abort(h)
	}
	if h.xml_state != nil { xml_state_destroy(h) }
	for h.nf > 0 {
		h.nf -= 1
		factored_cleanup(h, factored_at(h, h.nf))
	}
	h.arr_uniq_in_use = false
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
	if h.tracker0_used {
		destroy_tracker(&h.tracker0, h.scratch)
		h.tracker0_used = false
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
		free(h.xml_ext, h.scratch)
		h.xml_ext, h.xml_ext_owned = nil, false
	}
	destroy_first_arena(h)
}

@(private = "file")
REGEX_STACK_ROOM :: 2048

@(private)
run_regex_search :: proc(h: ^Checker, re: ^regex.Regex, text: string) -> (found: bool, ok: bool) {
	ready_automaton(h.plan, re)
	room: [REGEX_STACK_ROOM]u8 = ---
	sa: regex.Spill_Arena = ---
	regex.spill_arena_init(&sa, room[:], h.scratch)
	sc, merr := regex.scratch_make(regex.spill_allocator(&sa))
	if merr.kind != .None {
		h.fatal = .No_Memory
		return false, false
	}
	defer regex.scratch_destroy(&sc)
	f, serr := regex.search(re, text, 0, nil, &sc, remaining_steps(h))
	charge_steps(h, sc.spent)
	if serr.kind != .None {
		h.fatal = .Exceeded if serr.kind == .Steps else .No_Memory
		return false, false
	}
	return f, true
}

@(private)
run_judge_string :: proc(h: ^Checker, l: ^rules.Leaf, text: string) -> (fails: rules.Failures, ok: bool) {
	sc_ptr: ^regex.Scratch
	room: [REGEX_STACK_ROOM]u8 = ---
	sa: regex.Spill_Arena = ---
	sc: regex.Scratch
	if l.pattern != nil {
		ready_automaton(h.plan, l.pattern)
		regex.spill_arena_init(&sa, room[:], h.scratch)
		merr: regex.Error
		sc, merr = regex.scratch_make(regex.spill_allocator(&sa))
		if merr.kind != .None {
			h.fatal = .No_Memory
			return {}, false
		}
		sc_ptr = &sc
	}
	defer if sc_ptr != nil {
		regex.scratch_destroy(sc_ptr)
	}
	sf, rerr := rules.judge_string(l, text, sc_ptr, remaining_steps(h), h.scratch)
	if sc_ptr != nil { charge_steps(h, sc.spent) }
	if rerr.kind != .None {
		h.fatal = .Exceeded if rerr.kind == .Steps else .No_Memory
		return {}, false
	}
	if .No_Memory in sf {
		h.fatal = .No_Memory
		return {}, false
	}
	return sf, true
}

@(private)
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


// ============================================================================
// Scalar leaf evaluation
// ============================================================================

@(private)
doc_token_text :: proc(doc: ^tape.Document, t: tape.Token, allocator: runtime.Allocator) -> (text: string, owned: bool, ok: bool) {
	if (t.kind == .Null || t.kind == .True || t.kind == .False) && t.role != .Key { return "", false, true }
	room := tape.text_room(doc, t)
	if room == 0 {
		if s, tok := tape.node_text(doc, t, nil); tok { return s, false, true }
		if t.kind == .Number && doc.format != nil && .Binary in doc.format.caps { return "", false, false }
		return string(doc.src[t.lo:][:t.n]), false, true
	}
	buf, err := make([]u8, max(room, int(t.n)), allocator)
	if err != nil { return "", false, false }
	s, tok := tape.node_text(doc, t, buf)
	if !tok {
		delete(buf, allocator)
		return "", false, false
	}
	if raw_data(s) == raw_data(buf) && len(s) == len(buf) { return s, true, true }
	cloned, cerr := strings.clone(s, allocator)
	delete(buf, allocator)
	if cerr != nil { return "", false, false }
	return cloned, true, true
}

@(private)
token_decoded_scalar :: proc(h: ^Checker, t: tape.Token, buf: []u8) -> (text: string, owned: bool, ok: bool) {
	if t.kind == .Null || t.kind == .True || t.kind == .False { return "", false, true }
	if t.spelling & tape.SPELLING_DECODE == 0 && !(t.kind == .Number && h.is_binary) {
		return string(h.src[t.lo:][:t.n]), false, true
	}
	doc := tape.Document{src = h.src, format = h.format, ext = h.xml_ext}
	if tape.text_room(&doc, t) <= len(buf) {
		if s, tok := tape.node_text(&doc, t, buf); tok { return s, false, true }
	}
	return doc_token_text(&doc, t, h.scratch)
}

@(private)
token_key_text :: proc(h: ^Checker, t: tape.Token) -> (text: string, owned: bool, ok: bool) {
	if t.spelling & tape.SPELLING_DECODE == 0 && !(t.kind == .Number && h.is_binary) {
		return string(h.src[t.lo:][:t.n]), false, true
	}
	doc := tape.Document{src = h.src, format = h.format, ext = h.xml_ext}
	return doc_token_text(&doc, t, h.scratch)
}

@(private)
resolve_plain_token :: proc(h: ^Checker, l: ^rules.Leaf, text: string) -> (kind: tape.Kind, num_val: spell.Number, has_num: bool) {
	for pass in 0 ..< 2 {
		all := pass == 1
		if (all || .Null in l.plain) && (len(text) == 0 || text == "null") {
			return .Null, {}, false
		}
		if all || .Bool in l.plain {
			if text == "true" { return .True, {}, false }
			if text == "false" { return .False, {}, false }
		}
		if (all || .Number in l.plain || .Integer in l.plain) && len(text) > 0 {
			if num, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); ok {
				return .Number, num, true
			}
		}
		if all || .String in l.plain {
			return .String, {}, false
		}
	}
	return .String, {}, false
}

@(private)
eval_scalar_leaf :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token) -> rules.Failures {
	buf: [128]u8 = ---
	text, owned, ok := token_decoded_scalar(h, t, buf[:])
	if !ok {
		if t.kind != .Number {
			h.fatal = .No_Memory
			return {}
		}
		text = ""
	}
	defer if owned {
		delete(text, h.scratch)
	}
	kind := t.kind
	plain_num: spell.Number
	has_plain_num := false
	if kind == .Plain { kind, plain_num, has_plain_num = resolve_plain_token(h, l, text) }
	return judge_scalar_core(h, l, kind, text, t, plain_num, has_plain_num)
}

@(private)
judge_scalar_token :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token, owner: ^Record, alt_site: []tape.Step = nil) -> bool {
	fails := eval_scalar_leaf(h, l, t)
	if h.fatal != .None { return false }
	if fails == {} { return true }
	if .Wrong_Kind in fails && h.is_xml && t.kind == .String {
		fails = eval_xml_scalar_leaf(h, l, t, fails)
		if h.fatal != .None { return false }
		if fails == {} { return true }
	}
	emit_leaf_failures(h, l, fails, t.lo, owner, false, alt_site)
	return false
}

@(private)
scalar_passes_leaf :: proc(h: ^Checker, l: ^rules.Leaf, t: tape.Token) -> bool {
	fails := eval_scalar_leaf(h, l, t)
	if fails == {} { return h.fatal == .None }
	if .Wrong_Kind in fails && h.is_xml && t.kind == .String {
		fails = eval_xml_scalar_leaf(h, l, t, fails)
		return h.fatal == .None && fails == {}
	}
	return false
}

@(private)
normalize_token_number :: proc(h: ^Checker, t: tape.Token, raw_text: string, buf: []u8) -> (text: string, owned: bool, ok: bool) {
	if (t.spelling != 0 || h.is_binary) && h.format != nil && h.format.number != nil {
		num := h.format.number(h.src, tape.Node(t))
		switch num.kind {
		case .Int:  return strconv.write_int(buf, i64(num.bits), 10), false, true
		case .Uint: return strconv.write_uint(buf, num.bits, 10), false, true
		case .Float:
			f := transmute(f64)num.bits
			if math.is_nan(f) || math.is_inf(f, 0) { return "", false, false }
			if h.is_binary {
				return strconv.write_float(buf, f, 'g', -1, 64, {}), false, true
			}
		case .Wide:
			if len(raw_text) == 0 { return "", false, false }
		}
	}
	return rules.normalize_decimal_text(raw_text, buf, h.scratch)
}

@(private)
scalar_passes_record :: proc(h: ^Checker, rec_idx: i32, t: tape.Token) -> bool {
	r := &h.plan.records[rec_idx]
	if .Held in r.flags {
		saved_q := h.quiet
		h.quiet = true
		ok := eval_held_scalar(h, r, t)
		h.quiet = saved_q
		return ok
	}
	if .Has_Attrs in r.fast_flags && h.xml_active {
		if !scalar_passes_record_attrs(h, r, t) { return false }
	}
	return true if r.rule_set == 0 else scalar_passes_leaf(h, &h.plan.leaves[r.rule_set - 1], t)
}

@(private = "file", cold)
judge_scalar_bytes :: #force_no_inline proc "contextless" (l: ^rules.Leaf, text: string) -> rules.Failures {
	if .Bytes not_in l.kinds { return {.Wrong_Kind} }
	return rules.judge_bytes(l, transmute([]u8)text)
}

@(private)
judge_scalar_core :: proc(h: ^Checker, l: ^rules.Leaf, token_kind: tape.Kind, text: string, t: tape.Token, plain_num: spell.Number, has_plain_num: bool) -> (fails: rules.Failures) {
	if l.kinds == {} { return {.Not_Allowed} }
	kind := token_kind
	#partial switch kind {
	case .Null:
		if .Null not_in l.kinds {
			fails += {.Wrong_Kind}
		}
	case .True, .False:
		if .Bool not_in l.kinds {
			fails += {.Wrong_Kind}
		}
	case .Number:
		want_num, want_int := .Number in l.kinds, .Integer in l.kinds
		if !want_num && !want_int {
			fails += {.Wrong_Kind}
		} else {
			num_buf: [64]u8 = ---
			num_text, num_owned := text, false
			defer if num_owned {
				delete(num_text, h.scratch)
			}
			small: Maybe(i64)
			is_int, non_finite, unspellable := false, false, false
			if has_plain_num {
				switch plain_num.kind {
				case .Int:  small, is_int = i64(plain_num.bits), true
				case .Uint:
					if plain_num.bits <= u64(max(i64)) { small = i64(plain_num.bits) }
					is_int = true
				case .Float, .Wide:
					if !rules.valid_decimal_text(num_text) {
						non_finite = true
					} else {
						is_int = !l.integer_spelled && rules.integral(rules.decimal_of(num_text))
					}
				}
			} else if !h.is_binary && t.spelling != 0 && (t.spelling & ~u16(0x1F0)) == 0 {
				is_int = true
				if !(l.minimum.set || l.maximum.set || l.multiple_of.set || l.has_enum) { return fails }
				if ((t.spelling >> 4) & 31) <= 18 && len(num_text) > 0 {
					p := raw_data(num_text)
					neg := p[0] == '-'
					v := i64(0)
					for i := 1 if neg else 0; i < len(num_text); i += 1 {
						v = v * 10 + i64(p[i] - '0')
					}
					if neg { v = -v }
					if l.fast {
						if l.minimum.set && (v < l.minimum.int || (v == l.minimum.int && l.minimum.exclusive)) {
							fails += {.Below_Minimum}
						}
						if l.maximum.set && (v > l.maximum.int || (v == l.maximum.int && l.maximum.exclusive)) {
							fails += {.Above_Maximum}
						}
						return fails
					}
					small = v
				}
			} else if (t.spelling != 0 || h.is_binary) && h.format != nil && h.format.number != nil {
				num := h.format.number(h.src, tape.Node(t))
				need_text := l.minimum.set || l.maximum.set || l.multiple_of.set || l.has_enum
				switch num.kind {
				case .Int:
					small, is_int = i64(num.bits), true
					if need_text && !l.fast { num_text = strconv.write_int(num_buf[:], i64(num.bits), 10) }
				case .Uint:
					if num.bits <= u64(max(i64)) { small = i64(num.bits) }
					is_int = true
					if need_text && !(l.fast && small != nil) {
						num_text = strconv.write_uint(num_buf[:], num.bits, 10)
					}
				case .Float:
					f := transmute(f64)num.bits
					if math.is_nan(f) || math.is_inf(f, 0) {
						non_finite = true
					} else if h.is_binary {
						if !want_num || need_text {
							num_text = strconv.write_float(num_buf[:], f, 'g', -1, 64, {})
							is_int = !l.integer_spelled && rules.integral(rules.decimal_of(num_text))
						}
					} else if nt, nown, nok := rules.normalize_decimal_text(num_text, num_buf[:], h.scratch); !nok {
						non_finite = true
					} else {
						num_text, num_owned = nt, nown
						is_int = !l.integer_spelled && rules.integral(rules.decimal_of(num_text))
					}
				case .Wide:
					if len(num_text) == 0 {
						unspellable = true
					} else if nt, nown, nok := rules.normalize_decimal_text(num_text, num_buf[:], h.scratch); !nok {
						unspellable = true
					} else {
						num_text, num_owned = nt, nown
						is_int = !l.integer_spelled && rules.integral(rules.decimal_of(num_text))
					}
				}
			} else {
				if len(num_text) > 0 && !strings.contains_any(num_text, ".eE") && rules.valid_decimal_text(num_text) {
					is_int = true
					if num, ok := spell.number_strict(transmute([]u8)num_text, 0, u64(len(num_text))); ok {
						if num.kind == .Int {
							small = i64(num.bits)
						} else if num.kind == .Uint && num.bits <= u64(max(i64)) {
							small = i64(num.bits)
						}
					}
				} else if rules.valid_decimal_text(num_text) {
					is_int = !l.integer_spelled && rules.integral(rules.decimal_of(num_text))
				} else {
					non_finite = true
				}
			}
			if non_finite {
				if !want_num { fails += {.Wrong_Kind} }
				num := h.format.number(h.src, tape.Node(t)) if h.format != nil && h.format.number != nil else spell.Number{}
				fv := transmute(f64)num.bits
				if l.minimum.set && !(num.kind == .Float && math.is_inf(fv, 1)) { fails += {.Below_Minimum} }
				if l.maximum.set && !(num.kind == .Float && math.is_inf(fv, -1)) { fails += {.Above_Maximum} }
				if l.multiple_of.set { fails += {.Not_Multiple} }
				if l.has_enum { fails += {.Not_A_Member} }
				return fails
			}
			if unspellable {
				if !want_num { fails += {.Wrong_Kind} }
				if l.minimum.set || l.maximum.set || l.multiple_of.set || l.has_enum {
					h.fatal = .Unsupported
				}
				return fails
			}
			if !want_num && !is_int {
				fails += {.Wrong_Kind}
			}
			fails += rules.judge_number(l, num_text, small)
			if l.has_enum {
				if !rules.enum_has(l, kind, num_text, h.scratch) {
					fails += {.Not_A_Member}
				}
				return fails
			}
		}
	case .String:
		if .String not_in l.kinds {
			fails += {.Wrong_Kind}
		} else {
			sf, sok := run_judge_string(h, l, text)
			if !sok { return }
			fails += sf
		}
	case .Bytes:
		fails += judge_scalar_bytes(l, text)
	}
	if l.has_enum && !rules.enum_has(l, kind, text, h.scratch) {
		fails += {.Not_A_Member}
	}
	return fails
}

@(private)
key_fails_leaf :: proc(h: ^Checker, l: ^rules.Leaf, text: string) -> rules.Failures {
	if l.kinds == {} { return {.Not_Allowed} }
	fails: rules.Failures
	if .String not_in l.kinds {
		fails += {.Wrong_Kind}
	} else {
		sf, sok := run_judge_string(h, l, text)
		if !sok {
			return {}
		}
		fails += sf
	}
	if l.has_enum && !rules.enum_has(l, .String, text, h.scratch) {
		fails += {.Not_A_Member}
	}
	return fails
}

@(private)
string_passes_leaf :: proc(h: ^Checker, l: ^rules.Leaf, text: string, at: u64, owner: ^Record, keys_site: []tape.Step = nil) -> bool {
	fails := key_fails_leaf(h, l, text)
	if h.fatal != .None { return false }
	if fails == {} { return true }
	has_ks := len(keys_site) > 0
	emit_leaf_failures(h, l, fails, at, owner, false, keys_site, "" if has_ks else "propertyNames", has_ks)
	return false
}

@(private)
emit_leaf_failures :: proc(h: ^Checker, l: ^rules.Leaf, fails: rules.Failures, at: u64, owner: ^Record, members: bool, alt_site: []tape.Step = nil, extra_kw := "", replace_top := false) {
	for k in fails {
		kw := keyword_of_kind(k, l, members)
		exp := rules.operand_text(l, k, members, h.scratch)
		emit_or_first(h, k, at, kw, exp, owner, extra_kw, alt_site, replace_top)
		if len(exp) > 0 { delete(exp, h.scratch) }
		if h.sink == nil || h.quiet { return }
	}
}

@(private)
eval_held_scalar :: proc(h: ^Checker, owner: ^Record, t: tape.Token) -> bool {
	if h.xml_active { return eval_held_scalar_xml(h, owner, t) }
	nodes := [1]tape.Node{tape.Node(t)}
	doc := tape.Document{src = h.src, nodes = nodes[:], format = h.format, ext = h.xml_ext}
	return eval_held_node(h, &doc, 0, owner, t.lo)
}


// ============================================================================
// Frame stack, seen bitmasks, trackers, and unified error recording
// ============================================================================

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
	for nm in tr.owned {
		delete(nm, scratch)
	}
	clear(&tr.owned)
	clear(&tr.names)
	clear(&tr.table)
}

@(private)
open_tracker :: proc(h: ^Checker) -> int {
	idx := h.tracked
	if idx == 0 {
		if !h.tracker0_used {
			h.tracker0 = {}
			h.tracker0.names.allocator, h.tracker0.owned.allocator, h.tracker0.table.allocator = h.scratch, h.scratch, h.scratch
			h.tracker0_used = true
		} else {
			reset_tracker(&h.tracker0, h.scratch)
		}
		h.tracked = 1
		return 0
	}
	if heap_idx := idx - 1; heap_idx == len(h.trackers) {
		tr: Key_Tracker
		tr.names.allocator, tr.owned.allocator, tr.table.allocator = h.scratch, h.scratch, h.scratch
		if _, err := append(&h.trackers, tr); err != nil { return -1 }
	} else {
		reset_tracker(&h.trackers[heap_idx], h.scratch)
	}
	h.tracked += 1
	return idx
}

@(private)
close_tracker :: proc(h: ^Checker) {
	if h.tracked > 0 { h.tracked -= 1 }
}

@(private)
tracker_has :: proc(tr: ^Key_Tracker, name: string) -> bool #no_bounds_check {
	if len(tr.names) == 0 {
		for i in 0 ..< tr.small_n {
			if tr.small[i] == name { return true }
		}
		return false
	}
	_, ok := tr.table[name]
	return ok
}

@(private)
tracker_add :: proc(h: ^Checker, tr: ^Key_Tracker, name: string, need_clone: bool) -> bool #no_bounds_check {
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

