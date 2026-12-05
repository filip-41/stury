// Factored held-container types and single-pass streaming evaluation runtime.
package check

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
MAX_FACTOR_PARTS :: 64

@(private)
MAX_FACTOR_PATTERNS :: 8

@(private)
CLOSING_ROOT :: u8(255)

@(private)
MAX_FACTOR_DEPTH :: 64

// Nesting limit of the gather, which also bounds the native recursion of `eval_parts`, `op_can_pass`,
// `emit_op_errors` and `gather_container`.
@(private)
MAX_GATHER_DEPTH :: 32

// Elements or members of a container `const` or `enum` value that factoring accepts. Each costs a compiled member
// of its own, so larger values stay on the unfactored path.
@(private)
MAX_FACTOR_CONST_LEN :: 1024

// Enum candidates of a container `enum` that are merged into one table.
@(private)
MAX_ENUM_CANDIDATES :: 16

@(private)
Factor_Op_Kind :: enum u8 {
	Part,
	All,
	Any,
	One,
	Not,
	If,
	Any_Mask,
	One_Mask,
}

@(private)
Factor_Op :: struct {
	kind:    Factor_Op_Kind,
	bit:     u8,
	is_enum: bool,
	is_dep:  bool,
	first:   i16,
	count:   i16,
	else_op: i16,
	mask:    u64,
	site:    []tape.Step,
}

@(private)
Member_Site :: struct {
	parts: u64,
	site:  []tape.Step,
}

@(private)
Factor_Table :: struct {
	keys:  []string,
	parts: []u64,
	all:   u64,
}

@(private)
Factor_Leaf :: struct {
	leaf:  i32,
	parts: u64,
	sites: []Member_Site,
}

@(private)
Factor_Choice :: struct {
	record: i32,
	parts:  u64,
	sites:  []Member_Site,
}

@(private)
Factor_Member :: struct {
	evals:        u64,
	refuse:       u64,
	table:        ^Factor_Table,
	table_leaves: []Factor_Leaf,
	leaves:       []Factor_Leaf,
	choices:      []Factor_Choice,
	refuse_sites: []Member_Site,
}

@(private)
Part_Const_Kind :: enum u8 {
	None,
	Const,
	Enum,
}

@(private)
Part_Meta :: struct {
	site:       []tape.Step,
	fail_leaf:  i32,
	const_kind: Part_Const_Kind,
	uneval_kw:  string,
	no_emit:    bool,
}

@(private)
Factored_Err_Kind :: enum u8 {
	Direct,
	Choice_Span,
}

@(private)
Factored_Err :: struct {
	kind:         Factored_Err_Kind,
	no_emit_mask: u64,
	err_kind:     Error_Kind,
	at:           u64,
	keyword:      string,
	expected:     string,
	member_name:  string,
	member_owned: bool,
	elem_idx:     u64,
	has_member:   bool,
	sites:        []Member_Site,
	part:         u8,
	extra_kw:     string,
	choice_from:  int,
	choice_to:    int,
	base_kw_len:  int,
}

@(private)
Seen_Member_Pos :: struct {
	name:       string,
	name_owned: bool,
	val_at:     u64,
	member_idx: i32,
	cls:        u8,
}

@(private)
Factor_Required :: struct {
	member: i32,
	parts:  u64,
}

@(private)
Factor_Presence :: struct {
	member: i32,
	part:   u8,
}

// Per-part count constraint (`minProperties`/`maxProperties` or `minItems`/`maxItems`).
@(private)
Factor_Count :: struct {
	min_n: u64,
	max_n: u64,
	parts: u64,
}

@(private)
Factor_Closing :: struct {
	part:        u8,
	is_false:    bool,
	can_emit:    bool,
	root_op:     i16,
	leaf:        i32,
	record:      i32,
	always_eval: u64,
	site:        []tape.Step,
}

@(private)
Uneval_Fail :: struct {
	closing_idx:  u16,
	is_choice:    bool,
	member_owned: bool,
	evals:        u64,
	elem_idx:     u64,
	at:           u64,
	member_name:  string,
	leaf:         i32,
	fails:        rules.Failures,
	choice_from:  int,
	choice_to:    int,
	base_kw_len:  int,
}

@(private)
Factor_Dep_Required :: struct {
	trigger: i32,
	wants:   []i32,
	parts:   u64,
	keyword: string,
}

@(private)
Factor_Keys :: struct {
	leaf:   i32,
	record: i32,
	parts:  u64,
	sites:  []Member_Site,
}

// `ops[0]` is a copy of the root op, so every other op sits one place above its build index.
// `block` is the first of `members` meta entries, and the end record sits at `block + members`.
// `monotone` means the ops hold no `Not` or `If`, so a failed part never turns a failed circuit into a pass.
// `direct_errors` means the ops are only parts and `All`, and no closings exist, so each failed part names its own error.
// `no_emit_mask` holds the parts whose errors the circuit does not collect, every part below a choice among them, so a
// check without `arm_errors` names from the circuit each failed part outside a choice and each failed choice once.
@(private)
Factor :: struct {
	n:                   u8,
	block:               i32,
	members:             i32,
	ops:                 []Factor_Op,
	monotone:            bool,
	direct_errors:       bool,
	uneval_false:        bool,
	has_false_closings:  bool,
	has_schema_closings: bool,
	need_key_name:       bool,
	has_replay_op:       bool,
	spine_leaf:          i32,
	patterns:            []^regex.Regex,
	class0:              ^Factor_Member,
	classes:             []^Factor_Member,
	required:            []Factor_Required,
	dep_required:        []Factor_Dep_Required,
	keys:                []Factor_Keys,
	presence:            []Factor_Presence,
	counts:              []Factor_Count,
	closings:            []Factor_Closing,
	part_meta:           []Part_Meta,
	all_parts:           u64,
	eval_all:            u64,
	no_emit_mask:        u64,
	replay_parts:        u64,
	attrs:               i32, // 1 + record index of compiled XML attribute object block, 0 for none
	cm:                  i32, // 1 + content model index into `Plan.content_models`, 0 for none
	arr:                 ^Factor_Array,
}

@(private)
Factored_Extra :: struct {
	unknown_hi:   [3]u64,
	has_unk_hi:   bool,
	uneval_fails: [dynamic]Uneval_Fail,
}

@(private)
Factored_Close_Flag :: enum u8 {
	Passed,
	Arr_Unique_Failed,
	Emitted,
	Uneval_Only_Fail,
}

@(private)
Factored_Close_Flags :: bit_set[Factored_Close_Flag; u8]

@(private)
Factored_Open :: struct {
	factor:              ^Factor,
	owner:               ^Record,
	failed:              u64,
	seen_mask:           u64,
	seen_wide:           []u64,
	seen_count:          u64,
	unknown_classes:     u64,
	active_member:       ^Factor_Member,
	saved_sink:          ^Sink,
	open_at:             u64,
	arr_state:           ^Arr_Open_State,
	doc:                 ^tape.Document,
	extra:               ^Factored_Extra,
	err_entries:         [dynamic]Factored_Err,
	seen_pos:            [dynamic]Seen_Member_Pos,
	choice_sink:         Sink,
	choice_no_member:    [dynamic]bool,
	doc_node:            tape.Node_Index,
	active_choice:       i32,
	parent_sp:           i32,
	unk_tracker:         i32,
	choice_mark:         i32,
	choice_base_kw:      i32,
	outer_kw_len:        i32,
	outer_kw_sp:         i32,
	cur_seen_idx:        i32,
	active_closing:      i16,
	cur_seen_cls:        u8,
	last_cls:            u8,
	saved_choice_fo:     i8,
	saved_quiet:         bool,
	saved_buffering:     bool,
	saved_no_factor:     bool,
	saved_failed:        bool,
	using_inline_uniq:   bool,
	arr_unique_failed:   bool,
	choice_sink_entered: bool,
	collect_errors:      bool,
	_pad:                [7]u8,
}

@(private)
Factor_Build :: struct {
	b:            ^Builder,
	d:            ^rules.Description,
	arena:        runtime.Allocator,
	tables:       runtime.Allocator,
	parts:        [dynamic]Part_Info,
	ops:          [dynamic]Factor_Op,
	patterns:     [dynamic]string,
	pat_re:       [dynamic]^regex.Regex,
	closings:     [dynamic]Factor_Closing,
	presence:     [dynamic]Presence_Build,
	contains:     [dynamic]Contains_Build,
	root_attrs:   i32,
	root_cm:      i32,
	spine_unique: bool,
	ok:           bool,
}

@(private)
Part_Info :: struct {
	obj:           i32,
	arr:           i32,
	scope:         i32,
	site:          []tape.Step,
	fail_leaf:     i32,
	const_kind:    Part_Const_Kind,
	uneval_kw:     string,
	min_members:   u64,
	max_members:   u64,
	eval_all:      bool,
	add_false:     bool,
	add_uneval:    bool,
	add_node:      rules.Node_Index,
	keys_node:     rules.Node_Index,
	keys_scope:    i32,
	keys_holds:    bool,
	no_eval:       bool,
	is_const:      bool,
	const_vals:    []rules.Member_Value,
	const_arr:     []rules.Value,
	unique_items:  bool,
	is_contains:   bool,
	is_presence:   bool,
	presence_name: string,
}

@(private)
Presence_Build :: struct {
	name: string,
	part: u8,
}

@(private)
Contains_Build :: struct {
	record: i32,
	min_c:  u64,
	max_c:  u64,
	evals:  bool,
	part:   u8,
}

@(private)
Choice_Sink_Guard :: struct {
	sink:      ^Sink,
	quiet:     bool,
	buffering: bool,
	choice_fo: i8,
}

@(private)
choice_sink_enter :: proc(h: ^Checker, fo: ^Factored_Open, fo_idx: int) -> (g: Choice_Sink_Guard, mark, outer_kw: int) {
	choice_sink_ensure(h, fo)
	g = {h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo}
	mark = len(fo.choice_sink.entries)
	outer_kw = factored_outer_kw_len(h, fo)
	h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo = &fo.choice_sink, false, true, i8(fo_idx)
	return
}

@(private)
choice_sink_leave :: #force_inline proc(h: ^Checker, g: Choice_Sink_Guard) {
	h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo = g.sink, g.quiet, g.buffering, g.choice_fo
}

@(private)
factor_class :: #force_inline proc "contextless" (f: ^Factor, cls: u8) -> ^Factor_Member #no_bounds_check {
	return f.class0 if len(f.classes) == 0 else f.classes[cls]
}

@(private = "file")
mark_unknown_class :: #force_inline proc(h: ^Checker, fo: ^Factored_Open, cls: u8) -> bool #no_bounds_check {
	if cls < 64 {
		fo.unknown_classes |= u64(1) << cls
		return true
	}
	return mark_unknown_class_hi(h, fo, cls)
}

@(private = "file", cold)
ensure_factored_extra :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open) -> ^Factored_Extra {
	if fo.extra != nil { return fo.extra }
	ex, err := new(Factored_Extra, h.scratch)
	if err != nil {
		h.fatal = .No_Memory
		return nil
	}
	ex.uneval_fails.allocator = h.scratch
	fo.extra = ex
	return ex
}

@(private = "file", cold)
mark_unknown_class_hi :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, cls: u8) -> bool #no_bounds_check {
	ex := ensure_factored_extra(h, fo)
	if ex == nil { return false }
	ex.has_unk_hi = true
	ex.unknown_hi[(cls - 64) >> 6] |= u64(1) << ((cls - 64) & 63)
	return true
}

@(private)
need_closing_choice_sink :: #force_inline proc "contextless" (h: ^Checker, fo: ^Factored_Open) -> bool #no_bounds_check {
	if fo.active_closing < 0 { return false }
	cl := fo.factor.closings[fo.active_closing]
	if !cl.can_emit { return false }
	return fo.collect_errors || (h.sink == nil && !fo.saved_quiet && !h.first_recorded && h.choice_depth == 0 && h.subwalk_fn == nil && fo.doc == nil)
}

// Opens the error span of the choice `fo` has active. A choice whose parts collect no errors is walked quietly.
@(private)
choice_sink_enter_open :: proc(h: ^Checker, fo: ^Factored_Open, fo_idx: int) {
	if fo.active_closing >= 0 {
		if !need_closing_choice_sink(h, fo) {
			fo.choice_mark, h.quiet = i32(len(fo.choice_sink.entries)), true
			return
		}
		_, mk, bk := choice_sink_enter(h, fo, fo_idx)
		fo.choice_mark, fo.choice_base_kw, fo.choice_sink_entered = i32(mk), i32(bk), true
		return
	}
	if fm := fo.active_member; fm != nil && fo.active_choice >= 0 && (fm.choices[fo.active_choice].parts & ~fo.factor.no_emit_mask) == 0 {
		fo.choice_mark, h.quiet = i32(len(fo.choice_sink.entries)), true
		return
	}
	_, mk, bk := choice_sink_enter(h, fo, fo_idx)
	fo.choice_mark, fo.choice_base_kw = i32(mk), i32(bk)
}

@(private)
choice_sink_restore_fo :: #force_inline proc(h: ^Checker, fo: ^Factored_Open, quiet := true) {
	h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo = fo.saved_sink, quiet, fo.saved_buffering, fo.saved_choice_fo
}


@(private)
factor_eval :: #force_inline proc "contextless" (f: ^Factor, failed: u64, op_idx: i16 = 0) -> bool #no_bounds_check {
	ok, _ := eval_parts(f, failed, op_idx, false)
	return ok
}

// Collects active parts for `unevaluated*` settlement (`for_errors = false`) or error-mode annotation gathering (`for_errors = true`).
@(private)
eval_parts :: proc "contextless" (f: ^Factor, failed: u64, op_idx: i16, $for_errors: bool) -> (passed: bool, active: u64) #no_bounds_check {
	op := f.ops[op_idx]
	switch op.kind {
	case .Part:
		bit := u64(1) << op.bit
		ok := (failed & bit) == 0
		return ok, bit if (ok || for_errors) else 0
	case .Any_Mask:
		alive := op.mask & ~failed
		return alive != 0, alive
	case .One_Mask:
		alive := op.mask & ~failed
		ok := alive != 0 && (alive & (alive - 1)) == 0
		return ok, alive if ok else 0
	case .All:
		acc, all_ok := u64(0), true
		for i in 0 ..< op.count {
			ok, sub := eval_parts(f, failed, op.first + i, for_errors)
			if !ok {
				if !for_errors { return false, 0 }
				all_ok = false
			}
			acc |= sub
		}
		return all_ok, acc
	case .Any:
		acc, hit := u64(0), false
		for i in 0 ..< op.count {
			if ok, sub := eval_parts(f, failed, op.first + i, for_errors); ok { hit, acc = true, acc | sub }
		}
		return hit, acc
	case .One:
		acc, hits := u64(0), 0
		for i in 0 ..< op.count {
			if ok, sub := eval_parts(f, failed, op.first + i, for_errors); ok { hits, acc = hits + 1, sub }
		}
		return hits == 1, acc if hits == 1 else 0
	case .Not:
		ok, _ := eval_parts(f, failed, op.first, false)
		return !ok, 0
	case .If:
		cond_ok, cond_parts := eval_parts(f, failed, op.first, for_errors)
		if cond_ok {
			if op.count < 0 { return true, cond_parts }
			th_ok, th_parts := eval_parts(f, failed, op.count, for_errors)
			when for_errors { return th_ok, cond_parts | (th_parts if th_ok else 0) }
			else { return th_ok, (cond_parts | th_parts) if th_ok else 0 }
		}
		if op.else_op < 0 { return true, 0 }
		el_ok, el_parts := eval_parts(f, failed, op.else_op, for_errors)
		return el_ok, el_parts if el_ok else 0
	}
	return false, 0
}

// Whether `parts` need no more judging: each has failed in a monotone circuit and none collects errors.
@(private)
judged :: #force_inline proc "contextless" (fo: ^Factored_Open, parts: u64) -> bool {
	return fo.factor.monotone && (parts & ~fo.failed) == 0 && !(fo.collect_errors && (parts & ~fo.factor.no_emit_mask) != 0)
}

@(private)
factor_doomed :: proc "contextless" (f: ^Factor, failed: u64) -> bool {
	return f.monotone && !op_can_pass(f, failed, 0)
}

@(private = "file")
op_can_pass :: proc "contextless" (f: ^Factor, failed: u64, op_idx: i16) -> bool #no_bounds_check {
	op := f.ops[op_idx]
	switch op.kind {
	case .Part:                return (failed & (u64(1) << op.bit)) == 0
	case .Any_Mask, .One_Mask: return (op.mask & ~failed) != 0
	case .All:
		for i in 0 ..< op.count {
			if !op_can_pass(f, failed, op.first + i) { return false }
		}
		return true
	case .Any, .One:
		for i in 0 ..< op.count {
			if op_can_pass(f, failed, op.first + i) { return true }
		}
		return false
	case .Not, .If:
		return true
	}
	return true
}

@(private)
fail_doomed_factored :: proc(h: ^Checker, fo: ^Factored_Open) {
	if h.nf > 0 { h.quiet = factored_at(h, 0).saved_quiet }
	h.failed = true
	if fo.arr_unique_failed {
		record_first_failure(h, .Not_Unique, fo.open_at, "uniqueItems", "", fo.owner)
		return
	}
	kind, kw := factored_circuit_first_err(fo.factor, fo.failed)
	record_first_failure(h, kind, fo.open_at, kw, "", fo.owner)
}

@(private)
factored_failing_op :: proc "contextless" (f: ^Factor, failed: u64) -> i16 #no_bounds_check {
	if len(f.ops) == 0 { return -1 }
	idx := i16(0)
	for {
		op := f.ops[idx]
		#partial switch op.kind {
		case .All:
			next := i16(-1)
			for i in 0 ..< op.count {
				if !factor_eval(f, failed, op.first + i) { next = op.first + i; break }
			}
			if next < 0 { return idx }
			idx = next
		case .If:
			if !op.is_dep { return idx }
			branch := op.count if factor_eval(f, failed, op.first) else op.else_op
			if branch < 0 || factor_eval(f, failed, branch) { return idx }
			idx = branch
		case:
			return idx
		}
	}
}

@(private, cold)
circuit_fail_needs_replay :: #force_no_inline proc "contextless" (f: ^Factor, failed: u64) -> bool #no_bounds_check {
	if len(f.ops) == 0 { return false }
	idx := i16(0)
	via_dep := false
	for {
		op := f.ops[idx]
		#partial switch op.kind {
		case .All:
			next := i16(-1)
			for i in 0 ..< op.count {
				if !factor_eval(f, failed, op.first + i) { next = op.first + i; break }
			}
			if next < 0 { return false }
			idx = next
		case .If:
			if op.is_dep { via_dep = true }
			branch := op.count if factor_eval(f, failed, op.first) else op.else_op
			if branch < 0 || factor_eval(f, failed, branch) { return false }
			idx = branch
		case .Part:
			return via_dep || (f.replay_parts & (u64(1) << op.bit)) != 0
		case:
			return false
		}
	}
}

@(private)
factored_circuit_first_err :: proc "contextless" (f: ^Factor, failed: u64) -> (kind: Error_Kind, kw: string) #no_bounds_check {
	if idx := factored_failing_op(f, failed); idx >= 0 {
		op := f.ops[idx]
		#partial switch op.kind {
		case .Any_Mask:
			if op.is_enum { return .Not_A_Member, "enum" }
		case .One_Mask:
			return (.Many_Arms if intrinsics.count_ones(op.mask & ~failed) > 1 else .No_Arm), "oneOf"
		case .One:
			hits := 0
			for i in 0 ..< op.count {
				if factor_eval(f, failed, op.first + i) { hits += 1 }
			}
			return (.Many_Arms if hits > 1 else .No_Arm), "oneOf"
		case .Not:
			return .Not_Allowed, "not"
		}
	}
	return .No_Arm, "anyOf"
}

@(private)
factored_can_record_first_outer :: proc "contextless" (h: ^Checker, fo: ^Factored_Open, stop_at_fo := true) -> bool #no_bounds_check {
	if h.sink != nil || h.first_recorded || fo.saved_quiet || h.choice_depth > 0 {
		return false
	}
	for i in 0 ..< h.nf {
		afi := factored_at(h, i)
		if stop_at_fo && afi == fo { break }
		if afi.saved_quiet || !afi.factor.direct_errors { return false }
	}
	return true
}

@(private)
factored_can_record_first :: proc "contextless" (h: ^Checker, fo: ^Factored_Open, stop_at_fo := true) -> bool #no_bounds_check {
	return fo.factor.direct_errors && factored_can_record_first_outer(h, fo, stop_at_fo)
}

@(private)
can_doom_factored :: #force_inline proc "contextless" (h: ^Checker, f: ^Factor, failed: u64) -> bool {
	if h.sink != nil || h.dups == .Last || h.dups == .Group || h.nest_depth != 0 || h.nf != 1 || h.choice_depth != 0 || !factor_doomed(f, failed) {
		return false
	}
	if !h.first_recorded && f.direct_errors && !factored_at(h, 0).saved_quiet && (h.subwalk_fn != nil || factored_at(h, 0).doc != nil) {
		return false
	}
	return true
}

@(private)
INLINE_FACTORED :: 4

@(private)
factored_at :: #force_inline proc "contextless" (h: ^Checker, idx: int) -> ^Factored_Open #no_bounds_check {
	return &h.factored_buf[idx] if idx < INLINE_FACTORED else &h.pool.factored[idx - INLINE_FACTORED]
}

@(private)
factored_open :: proc(h: ^Checker, owner: ^Record, f: ^Factor, at: u64) -> bool {
	if h.nf >= MAX_FACTOR_DEPTH { return false }
	fo: ^Factored_Open
	if h.nf < INLINE_FACTORED {
		fo = &h.factored_buf[h.nf]
	} else {
		pool := pool_ensure(h)
		if pool == nil { return false }
		pidx := h.nf - INLINE_FACTORED
		if pidx >= len(pool.factored) && resize(&pool.factored, pidx + 1) != nil {
			h.fatal = .No_Memory
			return false
		}
		fo = &pool.factored[pidx]
	}
	collect := h.sink != nil && !h.quiet && (f.direct_errors || !h.arm_errors)
	fo.factor, fo.owner = f, owner
	fo.failed, fo.seen_mask, fo.seen_wide, fo.seen_count, fo.unknown_classes = 0, 0, nil, 0, 0
	fo.active_member, fo.saved_sink, fo.open_at, fo.arr_state, fo.doc, fo.extra = nil, h.sink, at, nil, nil, nil
	fo.err_entries, fo.seen_pos, fo.choice_no_member = nil, nil, nil
	fo.choice_sink.entries, fo.choice_sink.arena_ready = nil, false
	fo.doc_node, fo.active_choice, fo.parent_sp, fo.unk_tracker = 0, -1, i32(h.sp), -1
	fo.choice_mark, fo.choice_base_kw, fo.outer_kw_len, fo.outer_kw_sp, fo.cur_seen_idx = 0, 0, 0, 0, 0
	fo.active_closing, fo.cur_seen_cls, fo.last_cls, fo.saved_choice_fo = -1, 0, 0, h.choice_sink_fo
	fo.saved_quiet, fo.saved_buffering, fo.saved_no_factor, fo.saved_failed = h.quiet, h.buffering_choice, h.no_factor, h.failed
	fo.using_inline_uniq, fo.arr_unique_failed, fo.choice_sink_entered, fo.collect_errors = false, false, false, collect
	if collect {
		fo.err_entries.allocator = h.scratch
		fo.seen_pos.allocator = h.scratch
		fo.choice_no_member.allocator = h.scratch
	}
	if f.members > 64 {
		pool := pool_ensure(h)
		if pool == nil { return false }
		buf := pool_seen_wide(h, pool, h.nf, (int(f.members) + 63) / 64)
		if buf == nil { return false }
		fo.seen_wide = buf
	}
	if f.arr != nil && !factored_arr_open(h, fo) { return false }
	h.nf += 1
	h.quiet, h.failed = true, false
	return true
}

@(private)
factored_cleanup :: #force_inline proc(h: ^Checker, fo: ^Factored_Open) {
	if fo.unk_tracker < 0 && !fo.using_inline_uniq && fo.arr_state == nil && fo.extra == nil && !fo.choice_sink.arena_ready && cap(fo.err_entries) == 0 && cap(fo.seen_pos) == 0 && cap(fo.choice_no_member) == 0 {
		return
	}
	factored_cleanup_slow(h, fo)
}

@(private = "file", cold)
factored_cleanup_slow :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open) {
	if fo.unk_tracker >= 0 {
		close_tracker(h)
		fo.unk_tracker = -1
	}
	if fo.using_inline_uniq { h.arr_uniq_in_use, fo.using_inline_uniq = false, false }
	if fo.arr_state != nil {
		free_arr_state(h, fo.arr_state)
		fo.arr_state = nil
	}
	if cap(fo.err_entries) > 0 {
		for &e in fo.err_entries {
			if len(e.expected) > 0 { delete(e.expected, h.scratch) }
			if e.member_owned { delete(e.member_name, h.scratch) }
		}
		delete(fo.err_entries)
		fo.err_entries = nil
	}
	if cap(fo.seen_pos) > 0 {
		for &sp in fo.seen_pos {
			if sp.name_owned { delete(sp.name, h.scratch) }
		}
		delete(fo.seen_pos)
		fo.seen_pos = nil
	}
	if cap(fo.choice_no_member) > 0 {
		delete(fo.choice_no_member)
		fo.choice_no_member = nil
	}
	if ex := fo.extra; ex != nil {
		if cap(ex.uneval_fails) > 0 {
			for &u in ex.uneval_fails {
				if u.member_owned { delete(u.member_name, h.scratch) }
			}
			delete(ex.uneval_fails)
		}
		free(ex, h.scratch)
		fo.extra = nil
	}
	if fo.choice_sink.arena_ready { sink_destroy(&fo.choice_sink) }
}

@(private)
choice_sink_ensure :: proc(h: ^Checker, fo: ^Factored_Open) {
	if fo.choice_sink.arena_ready { return }
	sink_init(&fo.choice_sink, h.scratch)
	if fo.choice_no_member.allocator.procedure == nil { fo.choice_no_member.allocator = h.scratch }
	// The sink lives for one factored value, so blocks of the arena's default size would cost a large allocation
	// per value.
	fo.choice_sink.arena.block_size, fo.choice_sink.arena.out_band_size = 1024, 256
}

@(private)
factored_outer_kw_len :: proc(h: ^Checker, fo: ^Factored_Open) -> int {
	if int(fo.outer_kw_sp) == h.sp + 1 { return int(fo.outer_kw_len) }
	tmp := make([dynamic]tape.Step, h.scratch)
	defer delete(tmp)
	append_current_keyword_path(h, &tmp, fo.owner)
	fo.outer_kw_len, fo.outer_kw_sp = i32(len(tmp)), i32(h.sp + 1)
	return len(tmp)
}

@(private)
factored_buf_err :: proc(h: ^Checker, fo: ^Factored_Open, e: Factored_Err) {
	if _, err := append(&fo.err_entries, e); err != nil {
		if len(e.expected) > 0 { delete(e.expected, h.scratch) }
		if e.member_owned { delete(e.member_name, h.scratch) }
		h.fatal = .No_Memory
	}
}

@(private)
factored_note_leaf_fails :: proc(
	h: ^Checker,
	fo: ^Factored_Open,
	l: ^rules.Leaf,
	fails: rules.Failures,
	at: u64,
	members: bool,
	sites: []Member_Site,
	part: u8,
	member_name: string,
	member_need_clone: bool,
	elem_idx: u64,
	has_member: bool,
	rec_first: ^bool,
	extra_kw := "",
) {
	if fo.collect_errors {
		for k in fails {
			kw := keyword_of_kind(k, l, members)
			exp := rules.operand_text(l, k, members, h.scratch)
			nm, nm_owned := member_name, false
			if has_member && fo.factor.arr == nil && member_need_clone && len(member_name) > 0 {
				cp, cerr := strings.clone(member_name, h.scratch)
				if cerr != nil {
					if len(exp) > 0 { delete(exp, h.scratch) }
					h.fatal = .No_Memory
					return
				}
				nm, nm_owned = cp, true
			}
			factored_buf_err(h, fo, Factored_Err{
				kind = .Direct, no_emit_mask = fo.factor.no_emit_mask, err_kind = k, at = at,
				keyword = kw, expected = exp, member_name = nm, member_owned = nm_owned,
				elem_idx = elem_idx, has_member = has_member, sites = sites, part = part, extra_kw = extra_kw,
			})
			if h.fatal != .None { return }
		}
		return
	}
	if rec_first != nil && rec_first^ && !h.first_recorded {
		for k in fails {
			kw := keyword_of_kind(k, l, members)
			exp := rules.operand_text(l, k, members, h.scratch)
			record_first_factored_err(h, fo, k, at, kw, exp, member_name, elem_idx, has_member, sites, part, extra_kw)
			if len(exp) > 0 { delete(exp, h.scratch) }
			rec_first^ = false
			return
		}
	}
}

@(private)
factored_mark_seen :: #force_inline proc "contextless" (fo: ^Factored_Open, idx: i32) -> bool #no_bounds_check {
	if fo.factor.members <= 64 {
		bit := u64(1) << uint(idx)
		if (fo.seen_mask & bit) != 0 { return true }
		fo.seen_mask |= bit
		return false
	}
	w, bit := idx >> 6, u64(1) << uint(idx & 63)
	if (fo.seen_wide[w] & bit) != 0 { return true }
	fo.seen_wide[w] |= bit
	return false
}

@(private)
factored_is_seen :: #force_inline proc "contextless" (fo: ^Factored_Open, idx: i32) -> bool #no_bounds_check {
	if fo.factor.members <= 64 { return (fo.seen_mask & (u64(1) << uint(idx))) != 0 }
	return (fo.seen_wide[idx >> 6] & (u64(1) << uint(idx & 63))) != 0
}

@(private)
factored_key :: proc(h: ^Checker, fo: ^Factored_Open, key: string, key_owned: bool, at: u64) -> (skip: bool, doomed: bool) #no_bounds_check {
	return factored_key_impl(false, h, fo, key, key_owned, at)
}

@(private, cold)
factored_key_xml :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, key: string, key_owned: bool, at: u64) -> (skip: bool, doomed: bool) #no_bounds_check {
	if h.sp > 0 && .Is_Object in h.frames[h.sp - 1].flags {
		if xml_cm_step(h, h.sp, key, at) { return false, true }
	}
	return factored_key_impl(true, h, fo, key, key_owned, at)
}

@(private = "file")
factored_key_impl :: #force_inline proc($XML: bool, h: ^Checker, fo: ^Factored_Open, key: string, key_owned: bool, at: u64) -> (skip: bool, doomed: bool) #no_bounds_check {
	if !charge_step_one(h) { return false, true }
	fo := fo
	f := fo.factor
	failed_before := fo.failed
	fo.seen_count += 1

	m := &h.plan.meta[f.block + f.members]
	idx := member_find(h.plan, m, key)
	when XML {
		if idx < 0 {
			if colon := strings.index_byte(key, ':'); colon > 0 {
				if lidx := member_find(h.plan, m, key[colon + 1:]); lidx >= 0 {
					idx = lidx
					if !xml_note_key_ns(h, key, key_owned, colon, at, fo.owner) { return false, true }
				}
			}
		} else if len(h.plan.target_ns) > 0 {
			if !xml_note_key_ns(h, key, key_owned, -1, at, fo.owner) { return false, true }
		}
	}
	fm: ^Factor_Member
	if idx >= 0 {
		if factored_mark_seen(fo, idx) && (h.dups == .First || h.dups == .Last || (h.dups == .Group && !h.in_doc_group)) {
			h.need_reread = true
			return false, true
		}
		fm = h.plan.uses[f.block + idx].member
	} else {
		if h.dups == .First || h.dups == .Last || (h.dups == .Group && !h.in_doc_group) {
			if fo.unk_tracker < 0 {
				fo.unk_tracker = i32(open_tracker(h))
				if fo.unk_tracker < 0 {
					h.fatal = .No_Memory
					return false, true
				}
			}
			tr := tracker_at(h, int(fo.unk_tracker))
			if tracker_has(tr, key) {
				h.need_reread = true
				return false, true
			}
			if !tracker_add(h, tr, key, key_owned) {
				h.fatal = .No_Memory
				return false, true
			}
		}
		if len(f.patterns) == 0 {
			fo.last_cls = 0
			fo.unknown_classes |= 1
			fm = f.class0
		} else {
			cls := pattern_class(h, f, key)
			if h.fatal != .None { return false, true }
			fo.last_cls = cls
			if !mark_unknown_class(h, fo, cls) { return false, true }
			fm = f.classes[cls]
		}
	}

	if len(f.keys) > 0 {
		rec_first := !fo.collect_errors && factored_can_record_first(h, fo)
		fo_idx := h.nf - 1
		for fk in f.keys {
			if !charge_step_one(h) { return false, true }
			if judged(fo, fk.parts) { continue }
			if fk.record >= 0 {
				if !eval_key_record(h, fo_idx, fk, key, &rec_first) { return false, true }
				fo = factored_at(h, fo_idx)
				continue
			}
			l := &h.plan.leaves[fk.leaf - 1]
			kfails := key_fails_leaf(h, l, key)
			if h.fatal != .None { return false, true }
			if kfails != {} {
				fo.failed |= fk.parts
				if (fo.collect_errors || rec_first) && (fk.parts & ~f.no_emit_mask) != 0 {
					for m := fk.parts & ~f.no_emit_mask; m != 0; m &= m - 1 {
						factored_note_leaf_fails(h, fo, l, kfails, at, false, nil, u8(intrinsics.count_trailing_zeros(m)), key, key_owned, 0, true, &rec_first, "propertyNames")
						if h.fatal != .None { return false, true }
						if !fo.collect_errors { break }
					}
				}
			}
		}
		if fo.failed != failed_before && can_doom_factored(h, f, fo.failed) {
			fo.active_member = nil
			return false, true
		}
	}

	fo.active_member = fm
	if fo.collect_errors && f.arr == nil { fo.cur_seen_idx, fo.cur_seen_cls = idx, fo.last_cls }
	need_err_val := fo.collect_errors && ((fm != nil && fm.refuse != 0) || f.has_false_closings || names_unevaluated(fo, fm))
	if fm == nil {
		return !(need_err_val || (f.has_schema_closings && need_schema_closing_cold(f, nil))), false
	}
	fo.failed |= fm.refuse
	need_refuse_val_err := fm.refuse != 0 && !fo.collect_errors && factored_can_record_first(h, fo) && (fm.refuse & ~f.no_emit_mask) != 0
	if !need_refuse_val_err && fo.failed != failed_before && can_doom_factored(h, f, fo.failed) { return false, true }
	if need_refuse_val_err { return false, false }
	alive := f.all_parts if (fo.collect_errors || !f.monotone) else (f.all_parts & ~fo.failed)
	need_val := fm.table != nil && (fm.table.all & alive) != 0
	for fl in fm.leaves {
		if need_val { break }
		need_val = (fl.parts & alive) != 0
	}
	for ch in fm.choices {
		if need_val { break }
		need_val = (ch.parts & alive) != 0
	}
	if need_val || need_err_val { return false, false }
	return !(f.has_schema_closings && need_schema_closing_cold(f, fm)), false
}

@(private = "file", cold)
eval_key_record :: #force_no_inline proc(h: ^Checker, fo_idx: int, fk: Factor_Keys, key: string, rec_first: ^bool) -> bool {
	fo := factored_at(h, fo_idx)
	f := fo.factor
	loud := (fo.collect_errors || rec_first^) && (fk.parts & ~f.no_emit_mask) != 0
	fr := &h.frames[h.sp - 1]
	had_key := .Has_Key in fr.flags
	if had_key { fr.flags -= {.Has_Key} }
	passed: bool
	mark, outer_kw: int
	if loud {
		guard: Choice_Sink_Guard
		guard, mark, outer_kw = choice_sink_enter(h, fo, fo_idx)
		passed = key_passes_record(h, key, fk.record, fo.owner, quiet = false)
		choice_sink_leave(h, guard)
	} else {
		passed = key_passes_record(h, key, fk.record, nil, quiet = true)
	}
	if had_key { h.frames[h.sp - 1].flags += {.Has_Key} }
	if h.fatal != .None { return false }
	fo = factored_at(h, fo_idx)
	if !passed {
		fo.failed |= fk.parts
		if loud {
			if end := len(fo.choice_sink.entries); end > mark {
				if fo.collect_errors {
					factored_buf_err(h, fo, Factored_Err{
						kind = .Choice_Span, no_emit_mask = f.no_emit_mask,
						choice_from = mark, choice_to = end, base_kw_len = outer_kw, sites = fk.sites,
					})
				} else {
					emit_first_choice_span_entry(h, fo, mark, outer_kw, fk.sites)
					rec_first^ = false
				}
			}
		}
	}
	return h.fatal == .None
}

@(private = "file")
key_passes_record :: proc(h: ^Checker, key_str: string, rec_idx: i32, owner: ^Record, quiet: bool) -> bool {
	key_bytes := transmute([]u8)key_str
	nodes := [1]tape.Node{{lo = 0, n = u32(len(key_bytes)), kind = .String, role = .Value}}
	synth := tape.Document{src = key_bytes, nodes = nodes[:], format = h.format}
	return subcheck_node(h, &synth, 0, rec_idx, nil, owner, quiet)
}

@(private = "file", cold)
need_schema_closing_cold :: #force_no_inline proc "contextless" (f: ^Factor, fm: ^Factor_Member) -> bool #no_bounds_check {
	evals := fm.evals if fm != nil else u64(0)
	for cl in f.closings {
		if !cl.is_false && (evals & cl.always_eval) == 0 { return true }
	}
	return false
}

@(private)
append_uneval_fail :: proc(h: ^Checker, fo: ^Factored_Open, entry: Uneval_Fail, key_owned: bool) {
	ex := ensure_factored_extra(h, fo)
	if ex == nil { return }
	e := entry
	if fo.factor.arr == nil && key_owned && len(e.member_name) > 0 {
		cp, cerr := strings.clone(e.member_name, h.scratch)
		if cerr != nil {
			h.fatal = .No_Memory
			return
		}
		e.member_name, e.member_owned = cp, true
	}
	if _, aerr := append(&ex.uneval_fails, e); aerr != nil {
		if e.member_owned { delete(e.member_name, h.scratch) }
		h.fatal = .No_Memory
	}
}

@(private)
record_uneval_choice_fail :: proc(h: ^Checker, fo: ^Factored_Open, ci: int, evals, elem_idx: u64, key: string, key_owned: bool, mark, end, base_kw: int) {
	append_uneval_fail(h, fo, Uneval_Fail{
		closing_idx = u16(ci), is_choice = true, evals = evals, elem_idx = elem_idx,
		member_name = key, choice_from = mark, choice_to = end, base_kw_len = base_kw,
	}, key_owned)
}

@(private = "file")
pattern_class :: proc(h: ^Checker, f: ^Factor, key: string) -> u8 {
	cls := u8(0)
	for re, i in f.patterns {
		found, ok := run_regex_search(h, re, key)
		if !ok { return 0 }
		if found { cls |= u8(1) << uint(i) }
	}
	return cls
}

// Where the value being judged sits in the container `fo` has open: the key of the member under an object, the index
// of the element under an array.
@(private)
value_place :: #force_inline proc "contextless" (h: ^Checker, fo: ^Factored_Open) -> (key: string, key_owned: bool, elem_idx: u64) {
	if fo.factor.arr != nil { return "", false, fo.seen_count - 1 }
	if h.sp > 0 { return h.frames[h.sp - 1].key_name, .Key_Owned in h.frames[h.sp - 1].flags, 0 }
	return
}

// Whether the value of member `fm` may be named by `unevaluated*: false`: a member no part evaluates, or any member when
// errors are collected over a circuit that may pass with a failed part, whose annotations are then dropped.
@(private = "file")
names_unevaluated :: #force_inline proc "contextless" (fo: ^Factored_Open, fm: ^Factor_Member) -> bool {
	f := fo.factor
	if !f.uneval_false { return false }
	if fo.collect_errors && !f.direct_errors { return true }
	return f.eval_all == 0 && (fm == nil || fm.evals == 0)
}

@(private)
factored_begin_value :: proc(h: ^Checker, fo: ^Factored_Open, fm: ^Factor_Member, val_at: u64) {
	if !fo.collect_errors || fo.factor.arr != nil { return }
	f := fo.factor
	has_key := h.sp > 0 && .Has_Key in h.frames[h.sp - 1].flags
	cur_key := h.frames[h.sp - 1].key_name if has_key else ""
	cur_owned := .Key_Owned in h.frames[h.sp - 1].flags if has_key else false
	clone_if :: proc(h: ^Checker, s: string, need: bool) -> (string, bool, bool) {
		if !need || len(s) == 0 { return s, false, true }
		cp, err := strings.clone(s, h.scratch)
		if err != nil {
			h.fatal = .No_Memory
			return "", false, false
		}
		return cp, true, true
	}
	need_uneval := names_unevaluated(fo, fm)
	if (need_uneval || f.has_false_closings) && has_key {
		nm, nm_owned, ok := clone_if(h, cur_key, cur_owned)
		if !ok { return }
		if _, aerr := append(&fo.seen_pos, Seen_Member_Pos{name = nm, name_owned = nm_owned, val_at = val_at, member_idx = fo.cur_seen_idx, cls = fo.cur_seen_cls}); aerr != nil {
			if nm_owned { delete(nm, h.scratch) }
			h.fatal = .No_Memory
			return
		}
	}
	if fm != nil && fm.refuse != 0 && (fm.refuse & ~f.no_emit_mask) != 0 {
		nm, nm_owned, ok := clone_if(h, cur_key, cur_owned)
		if !ok { return }
		factored_buf_err(h, fo, Factored_Err{
			kind = .Direct, no_emit_mask = f.no_emit_mask, err_kind = .Not_Allowed, at = val_at,
			keyword = "false", member_name = nm, member_owned = nm_owned, has_member = true, sites = fm.refuse_sites,
		})
	}
}

@(private)
factored_scalar :: proc(h: ^Checker, fo: ^Factored_Open, t: tape.Token) -> (doomed: bool) #no_bounds_check {
	fm := fo.active_member
	fo.active_member = nil
	if fo.collect_errors && fo.factor.arr == nil {
		factored_begin_value(h, fo, fm, t.lo)
		if h.fatal != .None { return true }
	}
	if fm == nil {
		if fo.factor.has_schema_closings {
			return factored_scalar_closings_only(h, fo, t)
		}
		return false
	}
	f := fo.factor
	failed_before := fo.failed
	collect := fo.collect_errors
	cur_key, cur_owned, elem_idx := value_place(h, fo)
	rec_first, probed := false, collect
	if !collect && fm.refuse != 0 && (fm.refuse & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
		record_first_factored_err(h, fo, .Not_Allowed, t.lo, "false", "", cur_key, elem_idx, true, fm.refuse_sites)
		rec_first = !h.first_recorded
	}

	if tbl := fm.table; tbl != nil {
		if !charge_step_one(h) { return true }
		matched_parts := u64(0)
		buf: [128]u8 = ---
		text, owned, text_ok := token_decoded_scalar(h, t, buf[:])
		if !text_ok {
			if t.kind != .Number {
				h.fatal = .No_Memory
				return true
			}
			fo.failed |= tbl.all
		} else {
			defer if owned {
				delete(text, h.scratch)
			}
			tk := tape.Kind.String if t.kind == .Plain else t.kind
			num_buf: [64]u8 = ---
			lookup_text, lookup_owned, valid_scalar := text, false, true
			if tk == .Number {
				nt, nown, nok := normalize_token_number(h, t, text, num_buf[:])
				if !nok {
					valid_scalar = false
				} else {
					lookup_text, lookup_owned = nt, nown
				}
			} else if t.kind == .Plain {
				str_parts := u64(0)
				if idx, found := rules.enum_find(tbl.keys, .String, text, h.scratch); found {
					str_parts = tbl.parts[idx]
				}
				tk, lookup_text = infer_plain_scalar_kind(text)
				if tk == .String {
					matched_parts = str_parts
					valid_scalar = false
				} else if str_parts != 0 {
					// A leaf that accepts the inferred plain kind resolves `text` as `tk`, not `.String`,
					// matching `resolve_plain_token`.
					for tfl in fm.table_leaves {
						if (tfl.parts & str_parts) == 0 { continue }
						pl := h.plan.leaves[tfl.leaf - 1].plain
						prefers_inferred :=
							(tk == .Null && .Null in pl) ||
							((tk == .True || tk == .False) && .Bool in pl) ||
							(tk == .Number && (.Number in pl || .Integer in pl))
						if prefers_inferred { str_parts &~= tfl.parts }
					}
					matched_parts = str_parts
				}
			}
			if valid_scalar {
				if idx, found := rules.enum_find(tbl.keys, tk, lookup_text, h.scratch); found {
					matched_parts |= tbl.parts[idx]
				}
			}
			fo.failed |= tbl.all & ~matched_parts
			if lookup_owned { delete(lookup_text, h.scratch) }
		}
		bad_tbl := tbl.all & ~matched_parts
		if bad_tbl != 0 && (bad_tbl & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
			for tfl in fm.table_leaves {
				if (tfl.parts & bad_tbl & ~f.no_emit_mask) == 0 { continue }
				l := &h.plan.leaves[tfl.leaf - 1]
				fails := eval_scalar_leaf(h, l, t)
				if h.fatal != .None { return true }
				if fails != {} {
					factored_note_leaf_fails(h, fo, l, fails, t.lo, false, tfl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
					if h.fatal != .None { return true }
					if !collect { break }
				}
			}
		}
	}

	for fl in fm.leaves {
		if !charge_step_one(h) { return true }
		if judged(fo, fl.parts) { continue }
		l := &h.plan.leaves[fl.leaf - 1]
		fails := eval_scalar_leaf(h, l, t)
		if h.fatal != .None { return true }
		if fails != {} {
			fo.failed |= fl.parts
			if (fl.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
				factored_note_leaf_fails(h, fo, l, fails, t.lo, false, fl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
				if h.fatal != .None { return true }
			}
		}
	}

	if len(fm.choices) > 0 {
		fo_idx := h.nf - 1
		for ch in fm.choices {
			if !charge_step_one(h) { return true }
			if judged(fo, ch.parts) { continue }
			if (ch.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
				guard, mark, outer_kw := choice_sink_enter(h, fo, fo_idx)
				passed := scalar_passes_record_emit(h, ch.record, t, fo.owner)
				choice_sink_leave(h, guard)
				if !passed {
					fo.failed |= ch.parts
					if end := len(fo.choice_sink.entries); end > mark {
						if collect {
							factored_buf_err(h, fo, Factored_Err{
								kind = .Choice_Span, no_emit_mask = f.no_emit_mask,
								choice_from = mark, choice_to = end, base_kw_len = outer_kw, sites = ch.sites,
							})
						} else {
							emit_first_choice_span_entry(h, fo, mark, outer_kw, ch.sites)
							rec_first = false
						}
					}
				}
			} else if !scalar_passes_record(h, ch.record, t) {
				fo.failed |= ch.parts
			}
			if h.fatal != .None { return true }
		}
	}
	if f.has_schema_closings {
		eval_scalar_closings(h, fo, fm, t, cur_key, cur_owned, elem_idx)
		if h.fatal != .None { return true }
	}
	return fo.failed != failed_before && can_doom_factored(h, f, fo.failed)
}

@(private = "file", cold)
factored_scalar_closings_only :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, t: tape.Token) -> bool #no_bounds_check {
	cur_key, cur_owned, elem_idx := value_place(h, fo)
	eval_scalar_closings(h, fo, nil, t, cur_key, cur_owned, elem_idx)
	return h.fatal != .None
}

@(private = "file", cold)
eval_scalar_closings :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, fm: ^Factor_Member, t: tape.Token, cur_key: string, cur_owned: bool, elem_idx: u64) #no_bounds_check {
	fo := fo
	f := fo.factor
	fm_evals := fm.evals if fm != nil else u64(0)
	fo_idx := h.nf - 1
	want_rec_err := fo.collect_errors || (h.sink == nil && !fo.saved_quiet && !h.first_recorded && h.choice_depth == 0 && h.subwalk_fn == nil && fo.doc == nil)
	for cl, ci in f.closings {
		if cl.is_false || (fm_evals & cl.always_eval) != 0 { continue }
		if !charge_step_one(h) { return }
		if cl.leaf > 0 {
			l := &h.plan.leaves[cl.leaf - 1]
			fails := eval_scalar_leaf(h, l, t)
			if h.fatal != .None { return }
			if fails != {} {
				append_uneval_fail(h, fo, Uneval_Fail{
					closing_idx = u16(ci), evals = fm_evals, elem_idx = elem_idx, at = t.lo,
					member_name = cur_key, leaf = cl.leaf, fails = fails,
				}, cur_owned)
				if h.fatal != .None { return }
			}
		} else if cl.record >= 0 {
			loud := cl.can_emit && want_rec_err
			passed: bool
			mark, outer_kw: int
			if loud {
				guard: Choice_Sink_Guard
				guard, mark, outer_kw = choice_sink_enter(h, fo, fo_idx)
				passed = scalar_passes_record_emit(h, cl.record, t, fo.owner)
				choice_sink_leave(h, guard)
			} else {
				passed = scalar_passes_record(h, cl.record, t)
			}
			if h.fatal != .None { return }
			fo = factored_at(h, fo_idx)
			if !passed {
				end := len(fo.choice_sink.entries) if loud else 0
				record_uneval_choice_fail(h, fo, ci, fm_evals, elem_idx, cur_key, cur_owned, mark, end, outer_kw)
				if h.fatal != .None { return }
			}
		}
	}
}

// True when the first error of this value may still be recorded. A value that fails nothing never asks.
@(private = "file")
probe_record_first :: #force_inline proc "contextless" (h: ^Checker, fo: ^Factored_Open, rec_first, probed: ^bool) -> bool {
	if !probed^ {
		probed^ = true
		rec_first^ = factored_can_record_first(h, fo)
	}
	return fo.collect_errors || rec_first^
}

@(private)
scalar_passes_record_emit :: proc(h: ^Checker, rec_idx: i32, t: tape.Token, owner: ^Record) -> bool {
	r := &h.plan.records[rec_idx]
	if .Held in r.flags { return eval_held_scalar(h, r, t) }
	if .Has_Attrs not_in r.fast_flags || !h.xml_active {
		return true if r.rule_set == 0 else judge_scalar_token(h, &h.plan.leaves[r.rule_set - 1], t, r)
	}
	ok := scalar_passes_record_emit_attrs(h, r, t)
	if h.fatal != .None { return false }
	if !ok && h.sink == nil { return false }
	if r.rule_set > 0 && !judge_scalar_token(h, &h.plan.leaves[r.rule_set - 1], t, r) { ok = false }
	return ok
}

@(private = "file")
infer_plain_scalar_kind :: proc "contextless" (text: string) -> (tape.Kind, string) {
	if len(text) == 0 || text == "null" { return .Null, "" }
	if text == "true" { return .True, "" }
	if text == "false" { return .False, "" }
	if _, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); ok { return .Number, text }
	return .String, text
}

@(private)
factored_container :: proc(h: ^Checker, fo: ^Factored_Open, t: tape.Token) -> (choice_rec: ^Record, use_fork: bool, skip: bool, doomed: bool) #no_bounds_check {
	fm := fo.active_member
	if fo.collect_errors && fo.factor.arr == nil {
		factored_begin_value(h, fo, fm, t.lo)
		if h.fatal != .None {
			fo.active_member = nil
			return nil, false, false, true
		}
	}
	f := fo.factor
	if fm == nil {
		if f.has_schema_closings {
			return factored_container_with_closings(h, fo, nil, t, 0, -1)
		}
		fo.active_member = nil
		return nil, false, true, false
	}
	collect := fo.collect_errors
	cur_key, cur_owned, elem_idx := value_place(h, fo)
	rec_first, probed := false, collect
	want_kind := rules.Kind.Object if t.kind == .Object else rules.Kind.Array
	if !collect && fm.refuse != 0 && (fm.refuse & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
		record_first_factored_err(h, fo, .Not_Allowed, t.lo, "false", "", cur_key, elem_idx, true, fm.refuse_sites)
		rec_first = !h.first_recorded
	}
	if tbl := fm.table; tbl != nil {
		fo.failed |= tbl.all
		if (tbl.all & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
			for tfl in fm.table_leaves {
				if (tfl.parts & ~f.no_emit_mask) == 0 { continue }
				l := &h.plan.leaves[tfl.leaf - 1]
				if fails := rules.judge_container(l, want_kind); fails != {} {
					factored_note_leaf_fails(h, fo, l, fails, t.lo, false, tfl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
					if h.fatal != .None { return nil, false, false, true }
					if !collect { break }
				}
			}
		}
	}
	for fl in fm.leaves {
		if !charge_step_one(h) { return nil, false, false, true }
		l := &h.plan.leaves[fl.leaf - 1]
		if fails := rules.judge_container(l, want_kind); fails != {} {
			fo.failed |= fl.parts
			if (fl.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, fo, &rec_first, &probed) {
				factored_note_leaf_fails(h, fo, l, fails, t.lo, false, fl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
				if h.fatal != .None { return nil, false, false, true }
			}
		}
	}
	if can_doom_factored(h, f, fo.failed) {
		fo.active_member = nil
		return nil, false, false, true
	}

	live_count, live_idx := 0, -1
	for ch, i in fm.choices {
		if !charge_step_one(h) { return nil, false, false, true }
		if judged(fo, ch.parts) { continue }
		live_count, live_idx = live_count + 1, i
	}
	if f.has_schema_closings {
		return factored_container_with_closings(h, fo, fm, t, live_count, live_idx)
	}
	if live_count == 0 {
		if fm_has_count_leaves(h.plan, fm, t.kind == .Object) {
			fo.active_choice = -1
			return &h.plan.records[h.plan.nothing - 1], false, false, false
		}
		fo.active_member = nil
		return nil, false, true, false
	}
	if live_count == 1 {
		fo.active_choice = i32(live_idx)
		return &h.plan.records[fm.choices[live_idx].record], false, false, false
	}
	return nil, true, false, false
}

@(private = "file", cold)
factored_container_with_closings :: #force_no_inline proc(h: ^Checker, fo: ^Factored_Open, fm: ^Factor_Member, t: tape.Token, live_count, live_idx: int) -> (choice_rec: ^Record, use_fork: bool, skip: bool, doomed: bool) #no_bounds_check {
	f := fo.factor
	want_kind := rules.Kind.Object if t.kind == .Object else rules.Kind.Array
	cur_key, cur_owned, elem_idx := value_place(h, fo)
	fm_evals := fm.evals if fm != nil else u64(0)
	live_cl_count, live_cl_idx := 0, -1
	for cl, ci in f.closings {
		if cl.is_false || (fm_evals & cl.always_eval) != 0 { continue }
		if !charge_step_one(h) { return nil, false, false, true }
		if cl.leaf > 0 {
			l := &h.plan.leaves[cl.leaf - 1]
			if fails := rules.judge_container(l, want_kind); fails != {} {
				append_uneval_fail(h, fo, Uneval_Fail{
					closing_idx = u16(ci), evals = fm_evals, elem_idx = elem_idx, at = t.lo,
					member_name = cur_key, leaf = cl.leaf, fails = fails,
				}, cur_owned)
				if h.fatal != .None { return nil, false, false, true }
			}
		} else if cl.record >= 0 {
			live_cl_count, live_cl_idx = live_cl_count + 1, ci
		}
	}
	total_live := live_count + live_cl_count
	if total_live == 0 {
		if fm != nil && fm_has_count_leaves(h.plan, fm, t.kind == .Object) {
			fo.active_choice, fo.active_closing = -1, -1
			return &h.plan.records[h.plan.nothing - 1], false, false, false
		}
		fo.active_member = nil
		return nil, false, true, false
	}
	if total_live == 1 {
		if live_count == 1 {
			fo.active_choice, fo.active_closing = i32(live_idx), -1
			return &h.plan.records[fm.choices[live_idx].record], false, false, false
		}
		fo.active_choice, fo.active_closing = -1, i16(live_cl_idx)
		return &h.plan.records[f.closings[live_cl_idx].record], false, false, false
	}
	return nil, true, false, false
}

@(private)
fm_has_count_leaves :: proc "contextless" (p: ^Plan, fm: ^Factor_Member, is_obj: bool) -> bool #no_bounds_check {
	if fm == nil { return false }
	for fl in fm.leaves {
		l := &p.leaves[fl.leaf - 1]
		counted := (l.min_members > 0 || l.max_members < max(u64)) if is_obj else (l.min_items > 0 || l.max_items < max(u64))
		if counted { return true }
	}
	return false
}

@(private)
finish_choice_leaf_counts :: proc "contextless" (h: ^Checker, outer_fo: ^Factored_Open, is_object: bool, cnt: u64, open_at: u64) #no_bounds_check {
	if outer_fo.active_member == nil { return }
	context = h.ctx^
	f := outer_fo.factor
	collect := outer_fo.collect_errors
	cur_key, cur_owned, elem_idx := value_place(h, outer_fo)
	rec_first, probed := false, collect
	for fl in outer_fo.active_member.leaves {
		l := &h.plan.leaves[fl.leaf - 1]
		fails := rules.judge_count(cnt, l.min_members, l.max_members) if is_object else rules.judge_count(cnt, l.min_items, l.max_items)
		if fails != {} {
			outer_fo.failed |= fl.parts
			if (fl.parts & ~f.no_emit_mask) != 0 && probe_record_first(h, outer_fo, &rec_first, &probed) {
				factored_note_leaf_fails(h, outer_fo, l, fails, open_at, is_object, fl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
			}
		}
	}
}

// Closes the innermost open factored container (object OR array), settling all deferred constraints.
@(private)
factored_close :: proc(h: ^Checker) -> (owner: ^Record, open_at: u64, final_failed: u64, flags: Factored_Close_Flags) {
	h.nf -= 1
	fo := factored_at(h, h.nf)
	f := fo.factor
	defer factored_cleanup(h, fo)

	owner, open_at = fo.owner, fo.open_at
	if fo.arr_unique_failed { flags += {.Arr_Unique_Failed} }
	choice_sink_restore_fo(h, fo, fo.saved_quiet)
	h.no_factor, h.failed = fo.saved_no_factor, fo.saved_failed

	if h.budget.steps > 0 {
		work := u64(len(f.ops) + len(f.required) + len(f.dep_required) + len(f.presence) + len(f.counts) + len(f.closings))
		if f.arr != nil { work += u64(len(f.arr.counts) + len(f.arr.contains)) }
		charge_steps(h, max(work, 1))
		if h.fatal != .None { return owner, open_at, fo.failed, flags }
	}

	failed := fo.failed
	spine_fail := false
	is_arr := f.arr != nil
	if is_arr {
		fa, st := f.arr, fo.arr_state
		if len(fa.contains) > 0 && st != nil {
			for c, ci in fa.contains {
				if hits := st.contains_hits[ci]; hits < c.min_contains || hits > c.max_contains {
					failed |= u64(1) << c.part
				}
			}
		}
		for cnt in fa.counts {
			if fo.seen_count < cnt.min_n || fo.seen_count > cnt.max_n { failed |= cnt.parts }
		}
		spine_fail = fa.spine_unique && fo.arr_unique_failed
	} else {
		for req in f.required {
			if !factored_is_seen(fo, req.member) { failed |= req.parts }
		}
		for dr in f.dep_required {
			if factored_is_seen(fo, dr.trigger) {
				for w in dr.wants {
					if !factored_is_seen(fo, w) {
						failed |= dr.parts
						break
					}
				}
			}
		}
		for pr in f.presence {
			if !factored_is_seen(fo, pr.member) { failed |= u64(1) << pr.part }
		}
		for cnt in f.counts {
			if fo.seen_count < cnt.min_n || fo.seen_count > cnt.max_n { failed |= cnt.parts }
		}
	}
	if len(f.closings) > 0 {
		failed = settle_nested_closings(h.plan, fo, failed)
	}

	if f.spine_leaf > 0 {
		l := &h.plan.leaves[f.spine_leaf - 1]
		lo := l.min_items if is_arr else l.min_members
		hi := l.max_items if is_arr else l.max_members
		if fo.seen_count < lo || fo.seen_count > hi { spine_fail = true }
	}
	circuit_ok := factor_eval(f, failed, 0)
	uneval_ok := true
	if f.uneval_false {
		ok, active := eval_parts(f, failed, 0, false)
		all_ev := all_items_evaluated(f.arr, fo.arr_state, fo.seen_count, active) if is_arr else all_members_evaluated(h.plan, fo, active)
		if !ok || !all_ev { uneval_ok = false }
	}
	if uneval_ok && f.has_schema_closings {
		uneval_ok = settle_root_closings(h.plan, fo, failed)
	}
	if !spine_fail && circuit_ok && uneval_ok {
		return owner, open_at, failed, flags + {.Passed}
	}
	uneval_only := !spine_fail && circuit_ok && !uneval_ok
	if uneval_only { flags += {.Uneval_Only_Fail} }
	if fo.collect_errors {
		emit_factored_errors(h, fo, failed)
		flags += {.Emitted}
	} else if factored_can_record_first(h, fo, stop_at_fo = false) || (uneval_only && factored_can_record_first_outer(h, fo, stop_at_fo = false)) {
		emit_factored_errors(h, fo, failed, first_only = true)
		if h.first_recorded { flags += {.Emitted} }
	}
	return owner, open_at, failed, flags
}

@(private = "file", cold)
settle_nested_closings :: #force_no_inline proc "contextless" (p: ^Plan, fo: ^Factored_Open, failed: u64) -> u64 #no_bounds_check {
	f := fo.factor
	res := failed
	for cl, ci in f.closings {
		if cl.part == CLOSING_ROOT { continue }
		cl_ok, cl_active := eval_parts(f, res, cl.root_op, false)
		if !cl_ok || !closing_passes(p, fo, ci, cl, cl_active, res) {
			res |= u64(1) << cl.part
		}
	}
	return res
}

@(private = "file", cold)
settle_root_closings :: #force_no_inline proc "contextless" (p: ^Plan, fo: ^Factored_Open, failed: u64) -> bool #no_bounds_check {
	f := fo.factor
	for cl, ci in f.closings {
		if cl.part != CLOSING_ROOT { continue }
		ok, active := eval_parts(f, failed, 0, false)
		if !ok || !closing_passes(p, fo, ci, cl, active, failed) {
			return false
		}
	}
	return true
}

@(private = "file")
closing_passes :: proc "contextless" (p: ^Plan, fo: ^Factored_Open, ci: int, cl: Factor_Closing, active, failed: u64) -> bool #no_bounds_check {
	f := fo.factor
	is_arr := f.arr != nil
	if cl.is_false {
		return all_items_evaluated(f.arr, fo.arr_state, fo.seen_count, active) if is_arr else all_members_evaluated(p, fo, active)
	}
	if fo.extra == nil || len(fo.extra.uneval_fails) == 0 { return true }
	if !is_arr {
		if (active & f.eval_all) != 0 { return true }
		for &u in fo.extra.uneval_fails {
			if int(u.closing_idx) == ci && (u.evals & active) == 0 { return false }
		}
		return true
	}
	fa, st := f.arr, fo.arr_state
	eval_all := (active & fa.eval_all_items) != 0
	if eval_all { return true }
	active_contains := u64(0)
	for c, c_i in fa.contains {
		c_bit := u64(1) << c.part
		if c.evals && ((c_bit & active) != 0) && ((c_bit & failed) == 0) {
			active_contains |= u64(1) << uint(c_i)
		}
	}
	for &u in fo.extra.uneval_fails {
		if int(u.closing_idx) != ci { continue }
		if (u.evals & active) != 0 { continue }
		if u.elem_idx >= u64(len(fa.prefix)) && eval_all { continue }
		if st != nil && int(u.elem_idx) < len(st.contains_evals) && (st.contains_evals[u.elem_idx] & active_contains) != 0 { continue }
		return false
	}
	return true
}

@(private = "file")
all_members_evaluated :: proc "contextless" (p: ^Plan, fo: ^Factored_Open, active: u64) -> bool #no_bounds_check {
	f := fo.factor
	if (active & f.eval_all) != 0 { return true }
	if f.members <= 64 {
		for mask := fo.seen_mask; mask != 0; mask &= mask - 1 {
			fm := p.uses[int(f.block) + int(intrinsics.count_trailing_zeros(mask))].member
			if (fm.evals & active) == 0 { return false }
		}
	} else {
		for word, w in fo.seen_wide {
			for m := word; m != 0; m &= m - 1 {
				fm := p.uses[int(f.block) + w * 64 + int(intrinsics.count_trailing_zeros(m))].member
				if (fm.evals & active) == 0 { return false }
			}
		}
	}
	for cls_mask := fo.unknown_classes; cls_mask != 0; cls_mask &= cls_mask - 1 {
		fm := factor_class(f, u8(intrinsics.count_trailing_zeros(cls_mask)))
		if (fm.evals & active) == 0 { return false }
	}
	if fo.extra != nil && fo.extra.has_unk_hi {
		for word, w in fo.extra.unknown_hi {
			for m := word; m != 0; m &= m - 1 {
				fm := factor_class(f, u8((w + 1) * 64 + int(intrinsics.count_trailing_zeros(m))))
				if (fm.evals & active) == 0 { return false }
			}
		}
	}
	return true
}
