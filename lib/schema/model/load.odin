// Iterative native `load`, `load_document`, and `load_value` (ZERO serialize-reparse, O(1) native stack!).
// Supports XML attributes/`#text`/`.Group`, DSV `infer=false`/`infer=true`/`no_header`, CBOR Tag 1/bytes,
// TOML 1.1 omitted seconds, >128-field structs, full `Budget` enforcement, and transactional rollback on error.
package model

import "base:runtime"
import "core:encoding/uuid"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/schema/rules"

Load_Opts :: struct { dups: tape.Duplicates, budget: tape.Budget, scratch: runtime.Allocator, validators: ^Validator_Registry }

@(private)
resolve_dups :: proc "contextless" (dups: tape.Duplicates, format: ^tape.Format) -> (tape.Duplicates, bool) {
	switch dups {
	case .Default:                       return (.Group if format != nil && format.dups == .Group else .Refuse), true
	case .Refuse, .First, .Last, .Group: return dups, true
	case .All:                           return .Default, false
	}
	return .Default, false
}

@(private)
Scratch_Scope :: struct { rb: hook.Read_Budget, local_mb: hook.Memory_Budget, arena: mem.Dynamic_Arena, spill: regex.Spill_Arena, has_arena: bool, out, scratch: runtime.Allocator }

@(private)
scratch_begin :: proc(sc: ^Scratch_Scope, opts: Load_Opts, allocator: runtime.Allocator) {
	if opts.scratch.procedure == mem.arena_allocator_proc && opts.budget.memory == 0 { sc.out, sc.scratch = allocator, opts.scratch; return }
	t_opts := tape.Options{budget = opts.budget, scratch = opts.scratch}
	sc.out = hook.read_budget(&sc.rb, t_opts, allocator)
	scr_backing := hook.scratch(t_opts, sc.out, &sc.local_mb)
	block_sz := 4 * 1024
	if opts.budget.memory > 0 && opts.budget.memory < u64(block_sz) { block_sz = max(int(opts.budget.memory / 2), 256) }
	mem.dynamic_arena_init(&sc.arena, scr_backing, scr_backing, block_size = block_sz)
	sc.has_arena, sc.scratch = true, mem.dynamic_arena_allocator(&sc.arena)
}

// The stack room a load, validate or patch takes its scratch from before the scope's arena, so a small value takes no
// block from it.
@(private)
SCRATCH_ROOM :: 8 << 10

@(private)
scratch_room :: proc(sc: ^Scratch_Scope, room: []u8) { regex.spill_arena_init(&sc.spill, room, sc.scratch); sc.scratch = regex.spill_allocator(&sc.spill) }

@(private)
scratch_end :: proc(sc: ^Scratch_Scope) { if sc.has_arena { mem.dynamic_arena_destroy(&sc.arena) } }
@(private)
oob_oom_error :: proc "contextless" (refused: bool) -> Error { return tape.Error(tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}) if refused else runtime.Allocator_Error.Out_Of_Memory }
@(private)
scratch_oom_error :: proc "contextless" (sc: ^Scratch_Scope) -> Error { return oob_oom_error(sc.rb.main.refused || sc.rb.scratch.refused || sc.local_mb.refused) }

@(private)
map_build_fault :: proc(berr: tape.Error, sink: ^Sink) -> Error {
	if f, is_fault := berr.(tape.Fault); is_fault && f.kind == .Duplicate_Key {
		if sink != nil { _ = sink_push(sink, .Duplicate_Key, f.at, nil) }
		return Model_Error{kind = .Duplicate_Key, at = f.at}
	}
	return berr
}

@(private)
push_oom :: #force_inline proc(oom: ^bool, s: ^[dynamic]$T, x: T) -> bool {
	if n := len(s); n < cap(s) { (^runtime.Raw_Dynamic_Array)(s).len = n + 1; s[n] = x; return true }
	if _, err := append(s, x); err != nil { oom^ = true; return false }
	return true
}

@(require_results)
load :: proc(m: ^Model($T), src: []u8, format: ^tape.Format, reads: ^tape.Reads, out: ^T, sink: ^Sink = nil, opts := Load_Opts{}, format_opts: tape.Format_Options = nil, allocator := context.allocator) -> Error {
	if format == nil || reads == nil || reads.build == nil || out == nil { return Model_Error{kind = .Bad_Option, want = {text = "format"}} }
	policy, ok := resolve_dups(opts.dups, format); if !ok { return Model_Error{kind = .Bad_Option, want = {text = "dups"}} }
	sc: Scratch_Scope; sp := (^Scratch_Scope)(rawptr(&sc)); scratch_begin(sp, opts, allocator); defer scratch_end(sp)
	room: [SCRATCH_ROOM]u8 = ---; scratch_room(sp, room[:])
	doc, berr := reads.build(format, src, {budget = opts.budget, dups = policy, format = format_opts, scratch = sp.scratch}, sp.scratch)
	if berr != nil { return map_build_fault(berr, sink) }
	defer tape.destroy(&doc)
	if len(doc.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "document"}} }
	if doc.partial != nil { return Model_Error{kind = .Unsupported, want = {text = "partial"}} }
	if m == nil { return Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_value_scoped_raw(&m.plan, m.judging, rules.Node_Ref{&doc, tape.ROOT}, rawptr(out), type_info_of(T), sink, opts, policy, sp, allocator, keys_once = policy == .Refuse)
}

@(require_results)
load_document :: proc(m: ^Model($T), doc: ^tape.Document, out: ^T, sink: ^Sink = nil, opts := Load_Opts{}, allocator := context.allocator) -> Error {
	if m == nil || doc == nil || out == nil || len(doc.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "document"}} }
	if doc.partial != nil { return Model_Error{kind = .Unsupported, want = {text = "partial"}} }
	return load_value_raw(&m.plan, m.judging, rules.Node_Ref{doc, tape.ROOT}, rawptr(out), type_info_of(T), sink, opts, allocator)
}

@(require_results)
load_value :: proc(m: ^Model($T), v: rules.Value, out: ^T, sink: ^Sink = nil, opts := Load_Opts{}, allocator := context.allocator) -> Error {
	if m == nil || out == nil { return Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	return load_value_raw(&m.plan, m.judging, v, rawptr(out), type_info_of(T), sink, opts, allocator)
}

@(private, require_results)
load_value_raw :: proc(plan: ^Type_Plan, judging: ^Applied, v: rules.Value, out: rawptr, ti: ^runtime.Type_Info, sink: ^Sink, opts: Load_Opts, allocator: runtime.Allocator) -> Error {
	if plan == nil || out == nil || len(plan.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	fmt: ^tape.Format; if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil { fmt = ref.doc.format }
	policy, ok := resolve_dups(opts.dups, fmt); if !ok { return Model_Error{kind = .Bad_Option, want = {text = "dups"}} }
	sc: Scratch_Scope; sp := (^Scratch_Scope)(rawptr(&sc)); scratch_begin(sp, opts, allocator); defer scratch_end(sp)
	room: [SCRATCH_ROOM]u8 = ---; scratch_room(sp, room[:])
	return load_value_scoped_raw(plan, judging, v, out, ti, sink, opts, policy, sp, allocator)
}

@(private)
load_value_scoped_raw :: proc(plan: ^Type_Plan, judging: ^Applied, v: rules.Value, out: rawptr, ti: ^runtime.Type_Info, sink: ^Sink, opts: Load_Opts, policy: tape.Duplicates, sc: ^Scratch_Scope, caller_out: runtime.Allocator, keys_once := false) -> Error {
	if plan == nil || out == nil || len(plan.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "target"}} }
	mem.zero(out, ti.size)
	from := len(sink.entries) if sink != nil else 0
	l, lerr := loader_make(plan, judging, policy, opts.budget, sink, sc.out, sc.scratch, validators = opts.validators)
	if lerr != nil { return scratch_oom_error(sc) }
	defer loader_cleanup(&l)
	l.keys_once = keys_once
	decode_loop(&l, plan.root, v, out, nil, nil)
	if sink != nil { order_sink(sink, from) }
	if err := loader_result_err(&l, sc); err != nil { free_value(out, ti, sc.out); return err }
	if opts.budget.memory > 0 { rebind_allocators(out, ti, sc.out, caller_out) }
	return nil
}

@(private)
loader_result_err :: proc(l: ^Loader, sc: ^Scratch_Scope) -> Error {
	if l.budget.exceeded.kind != .None { error_destroy(l.first, sc.out); return tape.Error(l.budget.exceeded) }
	if l.oom { error_destroy(l.first, sc.out); return scratch_oom_error(sc) }
	return l.first if l.first.kind != .None else nil
}

was_set :: proc(m: ^Model($T), $S: typeid, set: Fields_Set, name: string) -> bool {
	if m == nil { return false }
	si := find_struct_info(&m.plan, S)
	if si != nil { for f, i in si.fields { if f.odin_name == name { return fields_set_has(set, i) } } }
	return false
}

// Budget tracker & shared leaf checkers
@(private)
Budget_Tracker :: struct { limit: tape.Budget, max_depth, depth, nodes: u32, steps: u64, exceeded: tape.Exceeded }
@(private)
budget_init :: proc "contextless" (b: ^Budget_Tracker, limit: tape.Budget) { b^ = {limit = limit, max_depth = limit.depth if limit.depth > 0 else tape.DEFAULT_DEPTH} }
@(private)
budget_node :: #force_inline proc "contextless" (b: ^Budget_Tracker, at: u64) -> bool { b.nodes += 1; if b.limit.nodes > 0 && b.nodes > b.limit.nodes { b.exceeded = {at, .Nodes}; return false }; return true }
@(private)
budget_step :: #force_inline proc "contextless" (b: ^Budget_Tracker, at: u64) -> bool { b.steps += 1; if b.limit.steps > 0 && b.steps > b.limit.steps { b.exceeded = {at, .Steps}; return false }; return true }
@(private)
budget_enter :: #force_inline proc "contextless" (b: ^Budget_Tracker, at: u64) -> bool { b.depth += 1; if b.depth > b.max_depth { b.exceeded = {at, .Depth}; return false }; return true }
@(private)
budget_leave :: #force_inline proc "contextless" (b: ^Budget_Tracker) { if b.depth > 0 { b.depth -= 1 } }

@(private)
emit_leaf_fails :: proc(leaf: ^rules.Leaf, fails: bit_set[rules.Error_Kind; u64], members: bool, at: u64, steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, allocator, scratch: runtime.Allocator, silent: bool, secret := false) -> bool {
	if fails == {} { return true }
	if .No_Memory in fails {
		if oom != nil { oom^ = true }
		return false
	}
	op_buf: [64]u8 = ---
	for fk in fails {
		op, op_heap := "", false
		#partial switch fk {
		case .Too_Short: op = fmt_bound(op_buf[:], "at least ", i64(leaf.min_length), " character", true)
		case .Too_Long:  op = fmt_bound(op_buf[:], "at most ", i64(leaf.max_length), " character", true)
		case .Too_Few:   op = fmt_bound(op_buf[:], "at least ", i64(leaf.min_members if members else leaf.min_items), " member" if members else " element", true)
		case .Too_Many:  op = fmt_bound(op_buf[:], "at most ", i64(leaf.max_members if members else leaf.max_items), " member" if members else " element", true)
		case .Below_Minimum, .Above_Maximum:
			low := fk == .Below_Minimum; x := leaf.minimum if low else leaf.maximum
			if x.whole { op = fmt_bound(op_buf[:], ("greater than " if low else "less than ") if x.exclusive else ("at least " if low else "at most "), x.int, "", false) } else { op = rules.operand_text(leaf, fk, members, scratch); op_heap = true }
		case .Wrong_Kind: op = rules.operand_text(leaf, fk, members, scratch); op_heap = true
		}
		ok := record_failure(sink, first, oom, allocator, map_rules_kind(fk), at, steps, op, {}, silent, secret)
		if op_heap && len(op) > 0 { delete(op, scratch) }
		if !ok { return false }
	}
	return false
}

@(private)
fmt_bound :: proc "contextless" (buf: []u8, pfx: string, v: i64, noun: string, unsigned: bool) -> string #no_bounds_check {
	pos := len(pfx); copy(buf, pfx)
	pos += spell.put_u64(raw_data(buf[pos:]), u64(v)) if unsigned else spell.put_i64(raw_data(buf[pos:]), v)
	if len(noun) > 0 { copy(buf[pos:], noun); pos += len(noun); if v != 1 { buf[pos] = 's'; pos += 1 } }
	return string(buf[:pos])
}

@(private)
check_string_leaf :: proc(plan: ^Type_Plan, re_scratch: ^regex.Scratch, rule_idx: i32, s: string, at: u64, steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, allocator, scratch: runtime.Allocator, silent: bool, secret := false) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &plan.leaves[rule_idx - 1]; fails, _ := rules.judge_string(leaf, s, re_scratch if leaf.pattern != nil else nil, 0, scratch)
	return emit_leaf_fails(leaf, fails, false, at, steps, sink, first, oom, allocator, scratch, silent, secret)
}
@(private)
check_number_leaf :: proc(plan: ^Type_Plan, rule_idx: i32, text: string, small: Maybe(i64), at: u64, steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, allocator, scratch: runtime.Allocator, silent: bool, secret := false) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &plan.leaves[rule_idx - 1]
	return emit_leaf_fails(leaf, rules.judge_number(leaf, text, small), false, at, steps, sink, first, oom, allocator, scratch, silent, secret)
}
@(private)
check_count_leaf :: proc(plan: ^Type_Plan, rule_idx: i32, n: u64, members: bool, at: u64, steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, allocator, scratch: runtime.Allocator, silent: bool, secret := false) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &plan.leaves[rule_idx - 1]
	return emit_leaf_fails(leaf, rules.judge_count(n, leaf.min_members if members else leaf.min_items, leaf.max_members if members else leaf.max_items), members, at, steps, sink, first, oom, allocator, scratch, silent, secret)
}

// Loader state and cross-format value extractors
@(private)
Loader :: struct {
	plan: ^Type_Plan, judging: ^Applied, validators: ^Validator_Registry, policy: tape.Duplicates, sink: ^Sink, first: Model_Error,
	oom, silent: bool, secret_depth: int, fail_count: u64, budget: Budget_Tracker, steps: [dynamic]tape.Step,
	rep: Report, re_scratch: regex.Scratch, allocator, scratch: runtime.Allocator,
	// The allocator of the value the load writes, which `allocator` is when no custom or probe swaps in `scratch`.
	out: runtime.Allocator,
	// Open arm probes, innermost last, the arm each probed union value chose, and the frames on the stack that read a
	// decoded value (validators and customs), so that a probe none reads takes a chosen arm without decoding it.
	probes: [dynamic]Probe, arms: map[Arm_Key]i32, observers: int,
	// Stacks in step with the frames: the members of the objects being read, the decoded text of their keys, and the
	// fields each struct being read has met. `scratch` is an arena, which never frees, so a key an entry or a step
	// holds stays readable when `texts` moves.
	entries: [dynamic]Obj_Entry, texts: [dynamic]u8, seen: [dynamic]Fields_Set,
	// The cursors of the document arrays being read. An array's cursor holds nothing to free.
	cursors: [dynamic]tape.Children,
	// Every object of the document holds each key once, as its build refused repeats.
	keys_once: bool,
}

// What a union's arm probe saved of the loader to restore when it ends, and whether its last arm failed.
@(private)
Probe :: struct { first: Model_Error, sink: ^Sink, allocator: runtime.Allocator, fail_count: u64, frame, steps, secret_depth, observers, entries, texts, seen, cursors: int, depth: u32, silent, failed: bool }

// A union read at a document node, under the rule of the field that holds it.
@(private)
Arm_Key :: struct { doc: ^tape.Document, node: tape.Node_Index, union_node, rule_idx: i32 }

@(private)
NO_ARM :: i32(-1)
@(private)
MANY_ARMS :: i32(-2)

@(private)
loader_make :: proc(plan: ^Type_Plan, judging: ^Applied, policy: tape.Duplicates, budget: tape.Budget, sink: ^Sink, allocator, scratch: runtime.Allocator, validators: ^Validator_Registry = nil) -> (l: Loader, err: runtime.Allocator_Error) {
	rs, rerr := regex.scratch_make(scratch); if rerr.kind != .None { return {}, .Out_Of_Memory }
	l = {plan = plan, judging = judging, validators = validators, policy = policy, sink = sink, re_scratch = rs, allocator = allocator, scratch = scratch, out = allocator}
	budget_init(&l.budget, budget); l.steps.allocator = scratch; l.probes.allocator = scratch; l.arms.allocator = scratch
	l.entries.allocator, l.texts.allocator, l.seen.allocator, l.cursors.allocator = scratch, scratch, scratch, scratch; report_init(&l.rep, scratch)
	return l, nil
}
@(private)
loader_cleanup :: proc(l: ^Loader) { report_destroy(&l.rep); regex.scratch_destroy(&l.re_scratch) }
@(private)
loader_stopped :: #force_inline proc "contextless" (l: ^Loader) -> bool { return l.oom || l.budget.exceeded.kind != .None || ((l.sink == nil || l.silent) && l.first.kind != .None) }
@(private)
loader_fail :: proc(l: ^Loader, kind: Error_Kind, at: u64, operand := "", want := Want{}) -> bool {
	l.fail_count += 1
	return record_failure(l.sink, &l.first, &l.oom, l.allocator, kind, at, l.steps[:], operand, want, l.silent, l.secret_depth > 0)
}
@(private)
value_offset :: proc "contextless" (v: rules.Value) -> u64 {
	if ref, ok := v.(rules.Node_Ref); ok && ref.doc != nil && int(ref.node) < len(ref.doc.nodes) { return ref.doc.nodes[ref.node].lo }
	return 0
}
// A tabular document's cells are text whatever they spell, so a cell reads as the number or boolean it spells.
@(private)
is_cell :: proc "contextless" (v: rules.Value) -> bool {
	ref, ok := v.(rules.Node_Ref)
	if !ok || ref.doc == nil || ref.doc.ext == nil { return false }
	_, tabular := ref.doc.ext.format.(tape.Tabular_Ext)
	return tabular
}
// An empty plain scalar, or an empty unquoted cell, reads as null.
@(private)
is_empty_cell :: proc "contextless" (v: rules.Value) -> bool {
	ref, ok := v.(rules.Node_Ref); if !ok || ref.doc == nil || int(ref.node) >= len(ref.doc.nodes) { return false }
	n := ref.doc.nodes[ref.node]
	return (n.kind == .Plain && n.n == 0) || (n.kind == .String && n.n == 0 && (n.spelling & tape.SPELLING_QUOTED) == 0 && is_cell(v))
}
@(private)
has_attributes :: proc "contextless" (v: rules.Value) -> bool {
	ref, ok := v.(rules.Node_Ref); if !ok || ref.doc == nil || .Attribute not_in ref.doc.present { return false }
	for f in tape.facts_of(ref.doc, ref.node) { if f.kind == .Attribute { return true } }
	return false
}

// `cell` marks a value of text that reads as the number or boolean it spells, placed at `val_at`.
@(private)
Obj_Entry :: struct { key: string, key_at, val_at: u64, val: rules.Value, cap_only, cell: bool }

@(private)
entry_at :: proc "contextless" (e: Obj_Entry) -> u64 { return e.val_at if e.cell else value_offset(e.val) }

@(private)
clone_token_text :: proc(doc: ^tape.Document, tok: tape.Token, scratch: runtime.Allocator) -> (string, bool) {
	buf: [128]u8 = ---
	if s, ok := tape.node_text(doc, tok, buf[:]); ok { cl, err := strings.clone(s, scratch); return cl, err == nil }
	room := tape.text_room(doc, tok); if room <= 0 { return "", false }
	heap, err := make([]u8, room, scratch); if err != nil { return "", false }
	return tape.node_text(doc, tok, heap)
}

// The text of key or value token `tok`: a view of the document's text, or its decoding on `l.texts`.
@(private)
token_text :: proc(l: ^Loader, doc: ^tape.Document, tok: tape.Token) -> (string, bool) {
	buf: [128]u8 = ---
	s, ok := tape.node_text(doc, tok, buf[:])
	if ok && (len(s) == 0 || uintptr(raw_data(s)) < uintptr(&buf[0]) || uintptr(raw_data(s)) >= uintptr(&buf[0]) + uintptr(len(buf))) { return s, true }
	at := len(l.texts)
	room := len(s) if ok else tape.text_room(doc, tok); if room <= 0 { return "", false }
	if resize(&l.texts, at + room) != nil { l.oom = true; return "", false }
	if ok { copy(l.texts[at:], s) } else if s, ok = tape.node_text(doc, tok, l.texts[at:]); !ok { return "", false }
	resize(&l.texts, at + len(s))
	return string(l.texts[at:]), true
}

// Appends the members of object `v` to `l.entries` under the loader's duplicate policy, and returns where they start.
// Attributes come first and a markup element's text last as `#text`. Under `.Refuse` a repeated key fails here.
@(private, require_results)
extract_object :: proc(l: ^Loader, v: rules.Value) -> (lo: int, ok: bool) {
	lo = len(l.entries)
	repeats := false
	if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil && int(ref.node) < len(ref.doc.nodes) {
		if .Attribute in ref.doc.present {
			for f in tape.facts_of(ref.doc, ref.node) {
				if f.kind != .Attribute { continue }
				kt, vt := tape.attribute(ref.doc, f)
				ks, kok := token_text(l, ref.doc, kt); vs, vok := token_text(l, ref.doc, vt)
				if !kok || !vok || !push_oom(&l.oom, &l.entries, Obj_Entry{key = ks, key_at = kt.lo, val_at = vt.lo, val = rules.Value(vs), cell = true}) { l.oom = true; return lo, false }
			}
		}
		attributes := len(l.entries) - lo
		if n := ref.doc.nodes[ref.node]; n.kind == .Object {
			r := tape.Reader{doc = ref.doc}
			ch, p, cerr := tape.children(r, ref.node, l.scratch, .Group if l.keys_once else .Default)
			if cerr != nil { l.oom = true; return lo, false }
			defer tape.destroy_children(&ch)
			if p != .Found { return lo, false }
			// `.First` and `.Last` keep one member a key, the others take every member and compare keys only when
			// `children` found a repeat.
			kept := l.policy == .First || l.policy == .Last
			repeats = !ch.once && !kept
			for {
				kn, vn, np := tape.next_child(r, &ch, l.policy if kept else .Group)
				if np == .Missing { break }
				if np != .Found { return lo, false }
				ktok := ref.doc.nodes[kn] if kn != tape.NO_NODE else tape.cell_key(r, ch)
				kstr, kok := token_text(l, ref.doc, ktok)
				if !kok || !push_oom(&l.oom, &l.entries, Obj_Entry{key = kstr, key_at = ktok.lo, val = rules.Node_Ref{ref.doc, vn}}) { l.oom = true; return lo, false }
			}
			repeats ||= attributes > 0 && len(l.entries) - lo > attributes
		} else if attributes > 0 {
			if n.kind != .Null && !push_oom(&l.oom, &l.entries, Obj_Entry{key = "#text", key_at = n.lo, val = v}) { return lo, false }
		} else { return lo, false }
	} else if members, is_mem := v.([]rules.Member_Value); is_mem {
		for m in members { if !push_oom(&l.oom, &l.entries, Obj_Entry{key = m.key, val = m.value}) { return lo, false } }
		repeats = len(members) > 1
	} else { return lo, false }
	return lo, !repeats || merge_repeats(l, lo)
}

// Up to this many entries, `merge_repeats` compares keys without a table.
@(private)
MERGE_SCAN :: 16

// Applies the duplicate policy to the entries from `lo`, which may repeat a key: refuses, keeps the first or the last,
// or groups the values of a key in document order.
@(private)
merge_repeats :: proc(l: ^Loader, lo: int) -> bool {
	es := l.entries[lo:]
	index: map[string]int; wide := len(es) > MERGE_SCAN
	if wide { index.allocator = l.scratch }
	groups: map[int][dynamic]rules.Value; groups.allocator = l.scratch
	w := 0
	for i in 0 ..< len(es) {
		e, prev := es[i], -1
		if wide { prev = index[e.key] or_else -1 } else { for j in 0 ..< w { if es[j].key == e.key { prev = j; break } } }
		if prev < 0 {
			if wide { if _, merr := map_insert(&index, e.key, w); merr != nil { l.oom = true; return false } }
			es[w] = e; w += 1; continue
		}
		#partial switch l.policy {
		case .Refuse:
			if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(e.key))) { return false }
			_ = loader_fail(l, .Duplicate_Key, e.key_at); pop(&l.steps); return false
		case .Last: es[prev] = e
		case .Group:
			list, exists := &groups[prev]
			if !exists {
				ld, lerr := make([dynamic]rules.Value, 0, 4, l.scratch)
				if lerr != nil || !push_oom(&l.oom, &ld, es[prev].val) { l.oom = true; return false }
				if _, merr := map_insert(&groups, prev, ld); merr != nil { l.oom = true; return false }
				list = &groups[prev]
			}
			if !push_oom(&l.oom, list, e.val) { return false }
		}
	}
	for idx, list in groups { es[idx].val = list[:] }
	resize(&l.entries, lo + w)
	return true
}

// A cursor over the elements of document array `v`, and their count.
@(private)
open_array :: proc(l: ^Loader, v: rules.Value) -> (ch: tape.Children, n: int, ok: bool) {
	ref := v.(rules.Node_Ref) or_else {}; if ref.doc == nil { l.oom = true; return }
	r := tape.Reader{doc = ref.doc}
	count, p, lerr := tape.length(r, ref.node, l.scratch)
	c, cp, cerr := tape.children(r, ref.node, l.scratch)
	if lerr != nil || cerr != nil || p != .Found || cp != .Found { l.oom = true; return }
	return c, count, true
}

// The next element of the array `top` reads, `top.val` itself for a value `.Group` reads as a list of one.
@(private)
next_elem :: proc(l: ^Loader, top: ^Load_Frame, i: int) -> (rules.Value, bool) {
	if elems, is_list := top.val.([]rules.Value); is_list { return elems[i], true }
	if top.cur < 0 { return top.val, true }
	ref := top.val.(rules.Node_Ref)
	_, vn, np := tape.next_child({doc = ref.doc}, &l.cursors[top.cur]); if np != .Found { l.oom = true; return nil, false }
	return rules.Node_Ref{ref.doc, vn}, true
}

@(private)
extract_array :: proc(v: rules.Value, scratch: runtime.Allocator) -> ([]rules.Value, bool) {
	if elems, is_arr := v.([]rules.Value); is_arr { return elems, true }
	ref, is_ref := v.(rules.Node_Ref); if !is_ref || ref.doc == nil || int(ref.node) >= len(ref.doc.nodes) { return nil, false }
	r := tape.Reader{doc = ref.doc}; ch, p, cerr := tape.children(r, ref.node, scratch)
	if cerr != nil { return nil, false }
	defer tape.destroy_children(&ch)
	if p != .Found { return nil, false }
	out, oerr := make([dynamic]rules.Value, 0, 4, scratch); if oerr != nil { return nil, false }
	for {
		_, vn, np := tape.next_child(r, &ch)
		if np == .Missing { break }
		if np != .Found { return nil, false }
		if _, aerr := append(&out, rules.Node_Ref{ref.doc, vn}); aerr != nil { return nil, false }
	}
	return out[:], true
}

@(private)
extract_string :: proc(l: ^Loader, v: rules.Value, buf: []u8, cell: bool) -> (s: string, owned, ok: bool) {
	vk := rules.value_kind(v)
	if vk == .String { s, owned, ok = rules.value_string(v, buf, l.scratch); if !ok { l.oom = true }; return }
	if cell || is_cell(v) {
		#partial switch vk {
		case .True:   return "true", false, true
		case .False:  return "false", false, true
		case .Number: s, owned, ok = rules.value_number_text(v, buf, l.scratch); if !ok { l.oom = true }; return
		}
	}
	return "", false, false
}

@(private)
extract_number_text :: proc(l: ^Loader, v: rules.Value, buf: []u8, cell: bool) -> (s: string, owned, ok, non_finite: bool) {
	vk := rules.value_kind(v)
	if vk == .Number {
		if fv, is_f64 := v.(f64); is_f64 && (math.is_nan(fv) || math.is_inf(fv, 0)) { return "", false, false, true }
		if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil && ref.doc.format != nil && ref.doc.format.number != nil {
			if num, nok := tape.node_number(ref.doc, ref.node); nok && num.kind == .Float {
				if f := transmute(f64)num.bits; math.is_nan(f) || math.is_inf(f, 0) { return "", false, false, true }
			}
		}
		s, owned, ok = rules.value_number_text(v, buf, l.scratch)
		if !ok { if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil && tape.text_room(ref.doc, ref.node) > len(buf) { l.oom = true } }
		return s, owned, ok, false
	}
	if (cell || is_cell(v)) && vk == .String {
		ps, powned, pok := rules.value_string(v, buf, l.scratch); if !pok { l.oom = true; return "", false, false, false }
		if len(ps) > 0 { if _, num_ok := spell.number_strict(transmute([]u8)ps, 0, u64(len(ps))); num_ok { return ps, powned, true, false } }
		if powned { delete(ps, l.scratch) }
	}
	return "", false, false, false
}

@(private)
Load_Frame_Kind :: enum u8 { Node, Struct_Entries, Struct_Finish, Field_After, Node_After, List_Elems, Map_Entries, Map_Insert, Custom_Finish, Union_Probe, Run_Judged, Pop_Step, Leave_Depth }

@(private)
Frame_Flag :: enum u8 {
	Unique,      // the field holding the value wants its elements unique
	Not_Null,    // the field holding the value refuses null
	Cap,         // a map insert into a struct's capture of unknown members
	Secret,      // the step a `.Pop_Step` pops is of a secret field
	Cell,        // the value is text that reads as what it spells, placed at `at`
	Listed,      // the value's members are on `l.entries` from `lo`
	Scratch_Out, // a custom's load ran with `l.scratch` as its output allocator
}

@(private)
Frame_Flags :: bit_set[Frame_Flag; u8]

// One step of a load, run when it is on top of the stack. `node_idx` is the plan node it reads: of the value, the
// struct, the list's element, the map, the custom or the union. `idx` steps from `lo` to `hi` over `l.entries` for
// `.Struct_Entries` and `.Map_Entries`, from 0 to `hi` over a list's elements into `dest` for `.List_Elems`, and over
// a union's arms for `.Union_Probe`, which counts in `hi` the arms that matched and keeps the first in `fi`. `tag` is
// one past the index of the union whose tag key a struct's members skip, 0 for none. `idx` of a `.Cap` insert is its
// member's entry.
@(private)
Load_Frame :: struct {
	kind:                Load_Frame_Kind,
	flags:               Frame_Flags,
	node_idx:            i32,
	field_rule_idx, fi:  i32,
	seen, cur:           i32,
	tag, text_lo:        i32,
	idx, hi, lo:         int,
	at, start_fails:     u64,
	val:                 rules.Value,
	dest:                rawptr,
	si:                  ^Struct_Info,
	using _: struct #raw_union {
		using patch: struct { patch_existing: rawptr, patch_node: ^Patch_Node },
		using bufs:  struct { key_buf, val_buf: rawptr },
	},
}

when size_of(rawptr) == 8 { #assert(size_of(Load_Frame) == 128) }

@(private)
cell_flags :: #force_inline proc "contextless" (cell: bool) -> Frame_Flags { return {.Cell} if cell else {} }

@(private)
using_scratch_out :: #force_inline proc "contextless" (l: ^Loader) -> bool {
	return l.allocator.procedure == l.scratch.procedure && l.allocator.data == l.scratch.data
}

@(private)
texts_mark :: #force_inline proc "contextless" (l: ^Loader) -> i32 {
	return i32(len(l.texts)) if len(l.texts) <= int(max(i32)) else -1
}

@(private)
texts_restore :: #force_inline proc(l: ^Loader, mark: i32) {
	if mark >= 0 && int(mark) < len(l.texts) { resize(&l.texts, int(mark)) }
}

@(private)
decode_loop :: proc(l: ^Loader, root_idx: i32, root_val: rules.Value, root_dest, patch_existing: rawptr, patch_node: ^Patch_Node, root_rule_idx := i32(0)) {
	stack, serr := make([dynamic]Load_Frame, 0, 16, l.scratch); if serr != nil { l.oom = true; return }
	defer {
		for f in stack {
			if f.kind != .Map_Insert || .Scratch_Out in f.flags { continue }
			mtn := &l.plan.nodes[f.node_idx]
			if f.key_buf != nil { free_value(f.key_buf, l.plan.nodes[mtn.key_node].ti, l.out) }
			if f.val_buf != nil { free_value(f.val_buf, l.plan.nodes[mtn.child].ti, l.out) }
		}
		if len(l.probes) > 0 { probe_restore(l, l.probes[0]); clear(&l.probes) }
		delete(stack)
	}
	if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = root_idx, val = root_val, dest = root_dest, field_rule_idx = root_rule_idx, patch_existing = patch_existing, patch_node = patch_node}) { return }

	for len(stack) > 0 {
		if loader_stopped(l) && !probe_unwind(l, &stack) { break }
		top := &stack[len(stack) - 1]
		switch top.kind {
		case .Pop_Step:    f := pop(&stack); if .Secret in f.flags && l.secret_depth > 0 { l.secret_depth -= 1 }; if len(l.steps) > 0 { pop(&l.steps) }
		case .Leave_Depth: pop(&stack); budget_leave(&l.budget)
		case .Run_Judged:  f := pop(&stack); if !run_node_judged(l, &l.plan.nodes[f.node_idx], .Unique in f.flags, f.val) { l.fail_count += 1 }
		case .Union_Probe: union_probe_next(l, &stack)
		case .Custom_Finish:
			f := pop(&stack); l.allocator = l.scratch if .Scratch_Out in f.flags else l.out; l.observers -= 1; if l.fail_count != f.start_fails { continue }
			c := &l.plan.customs[l.plan.nodes[f.node_idx].custom_idx]
			if kind := c.convert_from(c.from, f.val_buf, f.dest, l.allocator); kind == .No_Memory { l.oom = true; return } else if kind != .None { _ = loader_fail(l, kind, f.at) }
		case .Field_After:
			f := pop(&stack); l.observers -= 1; if l.fail_count != f.start_fails { continue }
			fld := &f.si.fields[f.fi]
			run_after_validators(fld.afters, fld.named_validators, f.dest, l.plan.nodes[fld.node].ti, nil, l.validators, &l.rep, l.steps[:], f.at, l.sink, &l.first, &l.oom, &l.fail_count, l.allocator, l.scratch, l.silent, l.secret_depth > 0)
		case .Node_After:
			f := pop(&stack); l.observers -= 1; if l.fail_count != f.start_fails { continue }
			tn := &l.plan.nodes[f.node_idx]
			if len(tn.named_validators) > 0 {
				run_after_validators(nil, tn.named_validators, f.dest, tn.ti, nil, l.validators, &l.rep, l.steps[:], f.at, l.sink, &l.first, &l.oom, &l.fail_count, l.allocator, l.scratch, l.silent, l.secret_depth > 0)
			}
		case .Struct_Finish:
			f := pop(&stack); si, tn, partial := f.si, &l.plan.nodes[f.node_idx], f.patch_node != nil
			seen := l.seen[f.seen]; resize(&l.seen, int(f.seen))
			if !partial && len(si.validators) > 0 { l.observers -= 1 }
			if !partial {
				close_at := max(u64) - 1
				if ref, is_ref := f.val.(rules.Node_Ref); is_ref && ref.doc != nil && int(ref.node) < len(ref.doc.nodes) {
					rn := ref.doc.nodes[ref.node]
					if rn.kind >= .Array && ref.doc.format != nil && ref.doc.format.close_end != nil { if ce, cok := ref.doc.format.close_end(ref.doc, ref.node); cok { close_at = ce } } else if rn.kind < .Array { close_at = rn.lo + u64(rn.n) } else { close_at = u64(len(ref.doc.src)) }
				}
				for fld, fi in si.fields {
					if fields_set_has(seen, fi) || .Read_Only in fld.flags { continue }
					if .Has_Default in fld.flags {
						if fld.make_default(rawptr(uintptr(f.dest) + fld.offset), fld.default_data, l.allocator) != nil { l.oom = true; return }
					} else if .Required in fld.flags {
						if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(fld.name))) { return }
						if .Secret in fld.flags { l.secret_depth += 1 }
						cont := loader_fail(l, .Missing_Field, close_at)
						if .Secret in fld.flags && l.secret_depth > 0 { l.secret_depth -= 1 }
						pop(&l.steps); if !cont { break }
					}
				}
			}
			if loader_stopped(l) { budget_leave(&l.budget); continue }
			if !partial && tn.judged && !run_node_judged(l, tn, false, f.val) { l.fail_count += 1 }
			if loader_stopped(l) { budget_leave(&l.budget); continue }
			if !partial && l.fail_count == f.start_fails && len(si.validators) > 0 {
				run_after_validators(si.validators, nil, f.dest, nil, si, l.validators, &l.rep, l.steps[:], f.at, l.sink, &l.first, &l.oom, &l.fail_count, l.allocator, l.scratch, l.silent, l.secret_depth > 0)
			}
			budget_leave(&l.budget)
		case .Struct_Entries:
			if top.idx >= top.hi { resize(&l.entries, top.lo); texts_restore(l, top.text_lo); pop(&stack); continue }
			e := l.entries[top.idx]; top.idx += 1
			if top.tag > 0 && e.key == l.plan.unions[top.tag - 1].tag_key { continue }
			si := top.si; fi := -1 if e.cap_only else struct_find_field(si, e.key)
			if fi < 0 || .Read_Only in si.fields[fi].flags {
				if fi < 0 && si.capture_idx >= 0 {
					cap_tn := &l.plan.nodes[si.capture_node]; val_tn := &l.plan.nodes[cap_tn.child]
					val_buf, verr := runtime.mem_alloc(max(val_tn.size, 1), val_tn.align, l.scratch)
					if verr != nil || !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(e.key))) { l.oom = true; return }
					cap_flags: Frame_Flags = {.Cap, .Scratch_Out} if using_scratch_out(l) else {.Cap}
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step}) ||
					   !push_oom(&l.oom, &stack, Load_Frame{kind = .Map_Insert, node_idx = si.capture_node, dest = rawptr(uintptr(top.dest) + si.capture_offset), val_buf = raw_data(val_buf), flags = cap_flags, idx = top.idx - 1, start_fails = l.fail_count}) ||
					   !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = cap_tn.child, val = e.val, dest = raw_data(val_buf), at = e.val_at, flags = cell_flags(e.cell)}) { return }
				} else if si.forbid_extra || fi < 0 {
					if si.forbid_extra {
						if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(e.key))) { return }
						_ = loader_fail(l, .Not_Allowed, e.key_at); pop(&l.steps)
					} else if l.policy == .Refuse && !l.keys_once && rules.value_kind(e.val) >= .Array {
						// An unknown member is read only for the repeated keys `.Refuse` refuses in it.
						if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(e.key))) || !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step}) || !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = SKIP_NODE, val = e.val}) { return }
					}
				}
				continue
			}
			fld, total, partial := &si.fields[fi], len(si.fields), top.patch_node != nil
			if fields_set_set(&l.seen[top.seen], fi, total, l.scratch) != nil ||
			   (si.has_fields_set && fields_set_set((^Fields_Set)(uintptr(top.dest) + si.fields_set_offset), fi, total, l.allocator) != nil) ||
			   (partial && fields_set_set(&top.patch_node.present, fi, total, l.scratch) != nil) { l.oom = true; return }
			if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(fld.name))) { return }

			field_secret, field_val := .Secret in fld.flags, e.val
			if .Has_Before in fld.flags {
				mat, merr := clone_rules_value(e.val, l.scratch, l.scratch)
				if merr != nil { l.oom = true; pop(&l.steps); return }
				report_reset(&l.rep); field_val = fld.before(mat, &l.rep)
				if l.rep.failed || l.rep.oom { l.fail_count += 1; _ = emit_report(&l.rep, l.steps[:], entry_at(e), nil, l.sink, &l.first, &l.oom, l.allocator, l.scratch, l.silent, field_secret || l.secret_depth > 0); pop(&l.steps); continue }
			}
			child_existing: rawptr; child_patch: ^Patch_Node
			if partial && top.patch_existing != nil {
				if ftn := &l.plan.nodes[fld.node]; (ftn.kind == .Struct && l.plan.structs[ftn.struct_idx].has_fields_set) || (ftn.kind == .Maybe && l.plan.nodes[ftn.child].kind == .Struct) {
					child_existing, child_patch = rawptr(uintptr(top.patch_existing) + fld.offset), alloc_patch_child(top.patch_node, fi, total, l.scratch)
					if child_patch == nil { l.oom = true; pop(&l.steps); return }
				}
			}
			field_dest := rawptr(uintptr(top.dest) + fld.offset)
			if field_secret { l.secret_depth += 1 }
			if !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step, flags = {.Secret} if field_secret else {}}) { return }
			if (len(fld.afters) > 0 || len(fld.named_validators) > 0) && (!partial || .Write_Only in fld.flags) {
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Field_After, si = si, fi = i32(fi), dest = field_dest, at = entry_at(e), start_fails = l.fail_count}) { return }
				l.observers += 1
			}
			flags := cell_flags(e.cell); if .Has_Unique in fld.flags { flags += {.Unique} }; if .Not_Null in fld.flags { flags += {.Not_Null} }
			if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = fld.node, val = field_val, dest = field_dest, field_rule_idx = fld.rule_idx, flags = flags, patch_existing = child_existing, patch_node = child_patch, at = e.val_at}) { return }
		case .List_Elems:
			if top.idx >= top.hi { if top.cur >= 0 { resize(&l.cursors, int(top.cur)) }; pop(&stack); continue }
			i := top.idx; top.idx += 1
			ev, eok := next_elem(l, top, i); if !eok { return }
			stride := uintptr(l.plan.nodes[top.node_idx].size) if top.node_idx != SKIP_NODE else 0
			if !push_oom(&l.oom, &l.steps, tape.Step(tape.Index(i))) || !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step}) || !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = top.node_idx, val = ev, dest = rawptr(uintptr(top.dest) + uintptr(i) * stride)}) { return }
		case .Map_Entries:
			if top.idx >= top.hi { resize(&l.entries, top.lo); texts_restore(l, top.text_lo); pop(&stack); continue }
			e := l.entries[top.idx]; top.idx += 1
			tn := &l.plan.nodes[top.node_idx]; ktn, vtn := &l.plan.nodes[tn.key_node], &l.plan.nodes[tn.child]
			if !push_oom(&l.oom, &l.steps, tape.Step(tape.Name(e.key))) { return }
			kbuf, kerr := runtime.mem_alloc(max(ktn.size, 1), ktn.align, l.scratch)
			vbuf, verr := runtime.mem_alloc(max(vtn.size, 1), vtn.align, l.scratch)
			if kerr != nil || verr != nil { l.oom = true; pop(&l.steps); return }
			if !decode_map_key(l, ktn, e.key, raw_data(kbuf), e.key_at) { pop(&l.steps); continue }
			map_flags: Frame_Flags = {.Scratch_Out} if using_scratch_out(l) else {}
			if !push_oom(&l.oom, &stack, Load_Frame{kind = .Pop_Step}) ||
			   !push_oom(&l.oom, &stack, Load_Frame{kind = .Map_Insert, node_idx = top.node_idx, dest = top.dest, key_buf = raw_data(kbuf), val_buf = raw_data(vbuf), flags = map_flags, start_fails = l.fail_count}) {
				free_value(raw_data(kbuf), ktn.ti, l.allocator)
				return
			}
			if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = tn.child, val = e.val, dest = raw_data(vbuf), at = e.val_at, flags = cell_flags(e.cell)}) { return }
		case .Map_Insert:
			f := pop(&stack)
			mtn := &l.plan.nodes[f.node_idx]; key_ti, val_ti := l.plan.nodes[mtn.key_node].ti, l.plan.nodes[mtn.child].ti
			if l.fail_count != f.start_fails { if f.key_buf != nil { free_value(f.key_buf, key_ti, l.allocator) }; free_value(f.val_buf, val_ti, l.allocator); continue }
			m_info := runtime.type_info_base(mtn.ti).variant.(^runtime.Type_Info_Map).map_info
			rm := (^runtime.Raw_Map)(f.dest); if rm.allocator.procedure == nil { rm.allocator = l.allocator }
			if .Cap in f.flags {
				k_owned, kerr := strings.clone(l.entries[f.idx].key, l.allocator)
				if kerr != nil { free_value(f.val_buf, val_ti, l.allocator); l.oom = true; return }
				if _, merr := runtime.__dynamic_map_set_without_hash(rm, m_info, &k_owned, f.val_buf); merr != nil { delete(k_owned, l.allocator); free_value(f.val_buf, val_ti, l.allocator); l.oom = true; return }
			} else if _, merr := runtime.__dynamic_map_set_without_hash(rm, m_info, f.key_buf, f.val_buf); merr != nil {
				free_value(f.key_buf, key_ti, l.allocator); free_value(f.val_buf, val_ti, l.allocator); l.oom = true; return
			}
		case .Node:
			f := pop(&stack)
			if f.node_idx == SKIP_NODE { skip_value(l, &stack, f.val); continue }
			at := f.at if .Cell in f.flags else value_offset(f.val); if !budget_node(&l.budget, at) { return }
			tn, vk := &l.plan.nodes[f.node_idx], rules.value_kind(f.val)
			rule_idx, has_unique := f.field_rule_idx if f.field_rule_idx > 0 else tn.rule_idx, .Unique in f.flags || tn.has_unique
			if len(tn.named_validators) > 0 && f.patch_node == nil && tn.kind != .Maybe && tn.kind != .Ptr {
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node_After, node_idx = f.node_idx, dest = f.dest, at = at, start_fails = l.fail_count}) { return }
				l.observers += 1
			}
			#partial switch tn.kind {
			case .Maybe, .Ptr:
				if (vk == .Null || is_empty_cell(f.val)) && !reads_attributes(l, tn.child, f.val) {
					if l.oom { return }
					if .Not_Null in f.flags { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "non-null"}) } else if tn.kind == .Maybe && f.patch_node != nil { f.patch_node.set_null = true }
					continue
				}
				dest, inner_existing, inner_patch := f.dest, rawptr(nil), (^Patch_Node)(nil)
				if tn.kind == .Maybe {
					if f.patch_node != nil && l.plan.nodes[tn.child].kind == .Struct && f.patch_existing != nil && maybe_is_set(tn, f.patch_existing) {
						inner_existing, inner_patch, f.patch_node.partial_maybe = f.patch_existing, f.patch_node, true
					}
					if !tn.pure_maybe && tn.tag_size > 0 { one := u64(1); mem.copy(rawptr(uintptr(f.dest) + tn.tag_offset), &one, tn.tag_size) }
				} else {
					if !budget_enter(&l.budget, at) { return }
					ctn := &l.plan.nodes[tn.child]
					raw, aerr := runtime.mem_alloc(max(ctn.size, 1), ctn.align, l.allocator); if aerr != nil { l.oom = true; return }
					(^rawptr)(f.dest)^ = raw_data(raw); dest = raw_data(raw)
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .Leave_Depth}) { return }
				}
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = tn.child, val = f.val, dest = dest, field_rule_idx = rule_idx, flags = (f.flags & {.Cell}) + ({.Unique} if has_unique else {}), patch_existing = inner_existing, patch_node = inner_patch, at = at}) { return }
			case .Struct:
				si, listed := &l.plan.structs[tn.struct_idx], .Listed in f.flags; lo := f.lo if listed else len(l.entries); text_lo := f.text_lo if listed else texts_mark(l)
				if listed || vk == .Object || has_attributes(f.val) {
					if !listed { ok: bool; lo, ok = extract_object(l, f.val); if !ok { resize(&l.entries, lo); texts_restore(l, text_lo); continue } }
				} else if vk == .Array && is_cell(f.val) {
					ch, n, ok := open_array(l, f.val); if !ok { return }
					writable := 0; for &fld in si.fields { if .Read_Only not_in fld.flags { writable += 1 } }
					keep := n if (si.capture_idx >= 0 || si.forbid_extra) else min(n, writable)
					ref := f.val.(rules.Node_Ref); fi, kbuf := 0, [24]u8{}
					for k in 0 ..< keep {
						_, vn, np := tape.next_child({doc = ref.doc}, &ch); if np != .Found { l.oom = true; return }
						ev := rules.Value(rules.Node_Ref{ref.doc, vn})
						for fi < len(si.fields) && (.Read_Only in si.fields[fi].flags) { fi += 1 }
						e := Obj_Entry{key_at = value_offset(ev), val = ev}
						if fi < len(si.fields) { e.key = si.fields[fi].name; fi += 1 } else {
							at_text := len(l.texts)
							if _, terr := append(&l.texts, strconv.write_int(kbuf[:], i64(k + 1), 10)); terr != nil { l.oom = true; return }
							e.key, e.cap_only = string(l.texts[at_text:]), true
						}
						if !push_oom(&l.oom, &l.entries, e) { return }
					}
				} else { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "object"}); continue }
				if !budget_enter(&l.budget, at) || !budget_step(&l.budget, at) { return }
				if f.patch_node != nil { f.patch_node.struct_idx = tn.struct_idx }
				seen := len(l.seen); if !push_oom(&l.oom, &l.seen, Fields_Set{}) { return }
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Struct_Finish, node_idx = f.node_idx, val = f.val, dest = f.dest, si = si, seen = i32(seen), patch_node = f.patch_node, start_fails = l.fail_count, at = at}) { return }
				if f.patch_node == nil && len(si.validators) > 0 { l.observers += 1 }
				if len(l.entries) > lo {
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .Struct_Entries, si = si, dest = f.dest, seen = i32(seen), lo = lo, idx = lo, hi = len(l.entries), text_lo = text_lo, patch_existing = f.patch_existing, patch_node = f.patch_node, tag = f.tag}) { return }
				} else {
					texts_restore(l, text_lo)
				}
			case .Slice, .Dynamic, .Array, .Fixed_List:
				elems, is_list := f.val.([]rules.Value); n: int; ch: tape.Children
				if is_list { n = len(elems) } else if vk == .Array { ok: bool; ch, n, ok = open_array(l, f.val); if !ok { return } } else if l.policy == .Group && vk != .Null { n = 1 } else {
					_ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "array"}); continue
				}
				if !budget_enter(&l.budget, at) || !budget_step(&l.budget, at) { return }
				if (tn.kind == .Array && n < tn.count) || ((tn.kind == .Array || tn.kind == .Fixed_List) && n > tn.count) {
					if !loader_fail(l, .Too_Few if n < tn.count else .Too_Many, at) { budget_leave(&l.budget); continue }
				} else if !check_count_leaf(l.plan, rule_idx, u64(n), false, at, l.steps[:], l.sink, &l.first, &l.oom, l.allocator, l.scratch, l.silent, l.secret_depth > 0) {
					l.fail_count += 1; if loader_stopped(l) { budget_leave(&l.budget); continue }
				}
				ctn := &l.plan.nodes[tn.child]; elem_base, decode_n := uintptr(f.dest), n
				#partial switch tn.kind {
				case .Slice, .Dynamic:
					if tn.kind == .Dynamic { (^runtime.Raw_Dynamic_Array)(f.dest).allocator = l.allocator }
					if n > 0 {
						raw, aerr := runtime.mem_alloc(n * max(ctn.size, 1), ctn.align, l.allocator); if aerr != nil { l.oom = true; return }
						elem_base = uintptr(raw_data(raw))
						if tn.kind == .Slice { (^runtime.Raw_Slice)(f.dest)^ = {raw_data(raw), n} } else { (^runtime.Raw_Dynamic_Array)(f.dest)^ = {raw_data(raw), n, n, l.allocator} }
					}
				case .Array:      decode_n = min(n, tn.count)
				case .Fixed_List: decode_n = min(n, tn.count); (^int)(uintptr(f.dest) + tn.len_offset)^ = decode_n
				}
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Leave_Depth}) { return }
				if (has_unique || tn.judged) && !push_oom(&l.oom, &stack, Load_Frame{kind = .Run_Judged, node_idx = f.node_idx, val = f.val, flags = {.Unique} if has_unique else {}}) { return }
				if decode_n > 0 {
					cur := i32(-1); if !is_list && vk == .Array { cur = i32(len(l.cursors)); if !push_oom(&l.oom, &l.cursors, ch) { return } }
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .List_Elems, node_idx = tn.child, val = f.val, cur = cur, dest = rawptr(elem_base), hi = decode_n}) { return }
				}
			case .Map:
				if vk != .Object && !has_attributes(f.val) { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "object"}); continue }
				text_lo := texts_mark(l)
				lo, ok := extract_object(l, f.val); if !ok { resize(&l.entries, lo); texts_restore(l, text_lo); continue }
				if !budget_enter(&l.budget, at) || !budget_step(&l.budget, at) { return }
				if !check_count_leaf(l.plan, rule_idx, u64(len(l.entries) - lo), true, at, l.steps[:], l.sink, &l.first, &l.oom, l.allocator, l.scratch, l.silent, l.secret_depth > 0) {
					l.fail_count += 1; if loader_stopped(l) { resize(&l.entries, lo); texts_restore(l, text_lo); budget_leave(&l.budget); continue }
				}
				(^runtime.Raw_Map)(f.dest).allocator = l.allocator
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Leave_Depth}) { return }
				if tn.judged && !push_oom(&l.oom, &stack, Load_Frame{kind = .Run_Judged, node_idx = f.node_idx, val = f.val}) { return }
				if len(l.entries) > lo {
					if !push_oom(&l.oom, &stack, Load_Frame{kind = .Map_Entries, node_idx = f.node_idx, dest = f.dest, lo = lo, idx = lo, hi = len(l.entries), text_lo = text_lo}) { return }
				} else {
					texts_restore(l, text_lo)
				}
			case .Custom:
				ctn := &l.plan.nodes[tn.child]
				cbuf, cerr := runtime.mem_alloc(max(ctn.size, 1), ctn.align, l.scratch); if cerr != nil { l.oom = true; return }
				if tn.judged && !push_oom(&l.oom, &stack, Load_Frame{kind = .Run_Judged, node_idx = f.node_idx, val = f.val}) { return }
				saved := l.allocator; l.allocator = l.scratch
				scratch_out: Frame_Flags = {.Scratch_Out} if saved.procedure == l.scratch.procedure && saved.data == l.scratch.data else {}
				if !push_oom(&l.oom, &stack, Load_Frame{kind = .Custom_Finish, node_idx = f.node_idx, dest = f.dest, val_buf = raw_data(cbuf), flags = scratch_out, at = at, start_fails = l.fail_count}) ||
				   !push_oom(&l.oom, &stack, Load_Frame{kind = .Node, node_idx = tn.child, val = f.val, dest = raw_data(cbuf), field_rule_idx = rule_idx, at = at, flags = f.flags & {.Cell}}) { l.allocator = saved; return }
				l.observers += 1
			case .Union: decode_union_push(l, &stack, f.node_idx, tn, f.val, f.dest, rule_idx, at, .Cell in f.flags)
			case:       decode_scalar(l, tn, f.val, f.dest, rule_idx, .Not_Null in f.flags, at, .Cell in f.flags); if !loader_stopped(l) && tn.judged && !run_node_judged(l, tn, false, f.val) { l.fail_count += 1 }
			}
		}
	}
}

// The plan node of a value read only for the repeated keys `.Refuse` refuses in it.
@(private)
SKIP_NODE :: i32(-1)

// Members of no struct, which every key misses.
@(private, rodata)
SKIPPED_MEMBERS := Struct_Info{capture_idx = -1, capture_node = -1}

@(private)
skip_value :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, v: rules.Value) {
	#partial switch rules.value_kind(v) {
	case .Object:
		text_lo := texts_mark(l)
		lo, ok := extract_object(l, v)
		if ok && len(l.entries) > lo {
			_ = push_oom(&l.oom, stack, Load_Frame{kind = .Struct_Entries, si = &SKIPPED_MEMBERS, lo = lo, idx = lo, hi = len(l.entries), text_lo = text_lo})
		} else {
			resize(&l.entries, lo); texts_restore(l, text_lo)
		}
	case .Array:
		if elems, is_list := v.([]rules.Value); is_list {
			_ = push_oom(&l.oom, stack, Load_Frame{kind = .List_Elems, node_idx = SKIP_NODE, val = v, hi = len(elems)}); return
		}
		ch, n, ok := open_array(l, v); if !ok || n == 0 { return }
		cur := i32(len(l.cursors))
		if push_oom(&l.oom, &l.cursors, ch) { _ = push_oom(&l.oom, stack, Load_Frame{kind = .List_Elems, node_idx = SKIP_NODE, val = v, cur = cur, hi = n}) }
	}
}

@(private)
maybe_is_set :: proc(tn: ^Type_Node, ptr: rawptr) -> bool {
	if ptr == nil { return false }
	if tn.pure_maybe { return (^rawptr)(ptr)^ != nil }
	tag := u64(0); mem.copy(&tag, rawptr(uintptr(ptr) + tn.tag_offset), tn.tag_size)
	return tag != 0
}

// Unified scalar decoder shared by `load.odin` and `stream.odin`
@(private)
Scalar_Kind :: enum u8 { Wrong, Null, String, Number, True, False, Non_Finite }

@(private)
Scalar_Env :: struct {
	plan: ^Type_Plan, re_scratch: ^regex.Scratch, stream: ^Stream_Loader, stream_sf: ^Stream_Field,
	steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, fail_count: ^u64,
	allocator, scratch: runtime.Allocator, silent, secret, has_val, opt_sec, wrote: bool,
}

@(private)
scalar_want_text :: proc(plan: ^Type_Plan, tn: ^Type_Node) -> string {
	#partial switch tn.kind {
	case .Uuid:              return "uuid"
	case .Base64:            return "base64"
	case .Hex:               return "hex"
	case .Time:              return "date-time"
	case .Decimal:           return "decimal"
	case .Number_Text:       return "number"
	case .Bool, .Bool_Wide:  return "bool"
	case .Enum:              return "string" if plan.enums[tn.enum_idx].by_name else "integer"
	case .I8 ..= .F64:       return type_name_short(tn.ti)
	}
	return "string"
}

@(private)
scalar_emit_fails :: proc(e: ^Scalar_Env, leaf: ^rules.Leaf, fails: bit_set[rules.Error_Kind; u64], at: u64) -> bool {
	if fails == {} { return true }
	if e.stream != nil { return stream_emit_leaf_fails(e.stream, e.stream.sp, leaf, fails, false, at, e.stream_sf) }
	e.fail_count^ += 1
	return emit_leaf_fails(leaf, fails, false, at, e.steps, e.sink, e.first, e.oom, e.allocator, e.scratch, e.silent, e.secret)
}

@(private)
scalar_fail :: proc(e: ^Scalar_Env, kind: Error_Kind, at: u64, want := Want{}) -> bool {
	if e.stream != nil { return stream_fail(e.stream, kind, at, "", want, sf = e.stream_sf) }
	e.fail_count^ += 1
	return record_failure(e.sink, e.first, e.oom, e.allocator, kind, at, e.steps, "", want, e.silent, e.secret)
}

@(private)
scalar_check_string :: proc(e: ^Scalar_Env, rule_idx: i32, s: string, at: u64) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &e.plan.leaves[rule_idx - 1]; rs: ^regex.Scratch
	if leaf.pattern != nil { if e.stream != nil && !stream_ensure_re(e.stream) { return false }; rs = e.re_scratch }
	fails, _ := rules.judge_string(leaf, s, rs, 0, e.scratch)
	return scalar_emit_fails(e, leaf, fails, at)
}

@(private)
scalar_check_number :: proc(e: ^Scalar_Env, rule_idx: i32, text: string, small: Maybe(i64), at: u64) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &e.plan.leaves[rule_idx - 1]
	return scalar_emit_fails(e, leaf, rules.judge_number(leaf, text, small), at)
}

@(private)
decode_time_stored :: proc(e: ^Scalar_Env, tm: time.Time, dest: rawptr, rule_idx: i32, at: u64) -> bool {
	(^time.Time)(dest)^ = tm
	if rule_idx <= 0 { return true }
	fbuf: [40]u8 = ---
	if canon, cok := format_rfc3339_utc(tm, &fbuf); cok { return scalar_check_string(e, rule_idx, canon, at) }
	return true
}

@(private)
decode_scalar_common :: proc(e: ^Scalar_Env, tn: ^Type_Node, dest: rawptr, rule_idx: i32, not_null: bool, at: u64, vk: Scalar_Kind, text: string) -> bool {
	if (tn.kind == .Cstring || tn.kind == .Number_Text) && vk == .Null {
		if not_null { _ = scalar_fail(e, .Wrong_Kind, at, {tn.type, scalar_want_text(e.plan, tn)}); return false }
		return true
	}
	want_num := (tn.kind >= .I8 && tn.kind <= .F64) || tn.kind == .Number_Text || (tn.kind == .Enum && !e.plan.enums[tn.enum_idx].by_name)
	want_str := tn.kind == .String || tn.kind == .Email || tn.kind == .Cstring || tn.kind == .Bytes || tn.kind == .Uuid || tn.kind == .Base64 || tn.kind == .Hex || (tn.kind == .Time && vk != .Number) || (tn.kind == .Enum && e.plan.enums[tn.enum_idx].by_name)
	if (want_num || tn.kind == .Decimal) && vk == .Non_Finite { _ = scalar_fail(e, .Non_Finite, at); return false }
	if (want_num && vk != .Number) || (want_str && vk != .String) || (tn.kind == .Decimal && vk != .Number && vk != .String) || ((tn.kind == .Bool || tn.kind == .Bool_Wide) && vk != .True && vk != .False) {
		_ = scalar_fail(e, .Wrong_Kind, at, {tn.type, scalar_want_text(e.plan, tn)}); return false
	}

	#partial switch tn.kind {
	case .Bool, .Bool_Wide:
		bv := vk == .True
		switch tn.size {
		case 1: (^bool)(dest)^ = bv
		case 2: (^b16)(dest)^ = b16(bv)
		case 4: (^b32)(dest)^ = b32(bv)
		case 8: (^b64)(dest)^ = b64(bv)
		}
		return true
	case .String, .Email, .Cstring, .Bytes, .Uuid, .Base64, .Hex:
		if !scalar_check_string(e, rule_idx, text, at) { return false }
		ck := Error_Kind.None
		#partial switch tn.kind {
		case .String, .Email:
			if (e.first.kind == .None || e.has_val) && len(text) > 0 { cl, cerr := strings.clone(text, e.allocator); if cerr != nil { e.oom^ = true; return false }; (^string)(dest)^ = cl; e.wrote = true }
		case .Cstring:
			if e.first.kind == .None || e.has_val { cs, cerr := strings.clone_to_cstring(text, e.allocator); if cerr != nil { e.oom^ = true; return false }; (^cstring)(dest)^ = cs; e.wrote = true }
		case .Uuid:
			id: uuid.Identifier; id, ck = decode_uuid(text); if ck == .None && (e.first.kind == .None || e.has_val) { (^uuid.Identifier)(dest)^ = id }
		case .Hex:
			hx: Hex; hx, ck = decode_hex(text, e.allocator); if ck == .None { (^Hex)(dest)^ = hx; if len(hx) > 0 { e.wrote = true } }
		case .Bytes, .Base64:
			b64: Base64; b64, ck = decode_base64(text, e.allocator); if ck == .None { if tn.kind == .Bytes { (^[]u8)(dest)^ = ([]u8)(b64) } else { (^Base64)(dest)^ = b64 }; if len(b64) > 0 { e.wrote = true } }
		}
		if ck == .No_Memory { e.oom^ = true; return false }
		if ck != .None { _ = scalar_fail(e, ck, at); return false }
		return true
	case .I8 ..= .U64:
		small, k := parse_int_decimal(tn, text, dest)
		if k != .None { _ = scalar_fail(e, k, at, {tn.type, type_name_short(tn.ti)} if k == .Wrong_Kind else {}); return false }
		return scalar_check_number(e, rule_idx, text, small, at)
	case .F32, .F64:
		bad := false
		if tn.kind == .F32 { v, fok := strconv.parse_f32(text); bad = !fok || math.is_nan(v) || math.is_inf(v, 0); if !bad { (^f32)(dest)^ = v } } else { v, fok := strconv.parse_f64(text); bad = !fok || math.is_nan(v) || math.is_inf(v, 0); if !bad { (^f64)(dest)^ = v } }
		if bad { _ = scalar_fail(e, .Below_Minimum if strings.has_prefix(text, "-") else .Above_Maximum, at); return false }
		return scalar_check_number(e, rule_idx, text, nil, at)
	case .Number_Text, .Decimal:
		if tn.kind == .Decimal && vk == .String && (!rules.valid_decimal_text(text) || !scalar_check_string(e, rule_idx, text, at)) {
			if !rules.valid_decimal_text(text) { _ = scalar_fail(e, .No_Match, at) }
			return false
		}
		if !scalar_check_number(e, rule_idx, text, nil, at) { return false }
		if e.first.kind == .None || e.has_val {
			cl, cerr := strings.clone(text, e.allocator); if cerr != nil { e.oom^ = true; return false }
			(^Number_Text)(dest)^ = {text = cl, value = parse_f64_approx(cl)}; e.wrote = true
		}
		return true
	case .Time:
		tm, tk := time.Time{}, Error_Kind.No_Match
		if vk != .Number {
			tm, tk = decode_time(text, e.opt_sec)
		} else if n, nok := spell.number_strict(transmute([]u8)text, 0, u64(len(text))); nok {
			tm, tk = decode_epoch_time(n)
		}
		if tk != .None { _ = scalar_fail(e, tk, at); return false }
		return decode_time_stored(e, tm, dest, rule_idx, at)
	case .Enum:
		if k := parse_enum_text(&e.plan.enums[tn.enum_idx], tn.size, text, dest, true); k != .None {
			_ = scalar_fail(e, k, at, {tn.type, "integer"} if k == .Wrong_Kind else {}); return false
		}
		return true
	}
	_ = scalar_fail(e, .Unsupported, at)
	return false
}

@(private)
decode_scalar :: proc(l: ^Loader, tn: ^Type_Node, v: rules.Value, dest: rawptr, rule_idx: i32, not_null: bool, at: u64, cell: bool) {
	vk := rules.value_kind(v)
	env := Scalar_Env{plan = l.plan, re_scratch = &l.re_scratch, steps = l.steps[:], sink = l.sink, first = &l.first, oom = &l.oom, fail_count = &l.fail_count, allocator = l.allocator, scratch = l.scratch, silent = l.silent, secret = l.secret_depth > 0, has_val = l.sink != nil && !l.silent}
	buf: [256]u8 = ---
	#partial switch tn.kind {
	case .Bytes:
		if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil && int(ref.node) < len(ref.doc.nodes) && ref.doc.nodes[ref.node].kind == .Bytes {
			s, owned, ok := rules.value_string(v, buf[:], l.scratch); defer if owned { delete(s, l.scratch) }
			if !ok { l.oom = true; return }
			if len(s) > 0 { cp, cerr := make([]u8, len(s), l.allocator); if cerr != nil { l.oom = true; return }; copy(cp, s); (^[]u8)(dest)^ = cp }
			return
		}
	case .Time:
		if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil { env.opt_sec = tape.date_kind(ref.doc, ref.node) != .None }
	case .Bit_Set: decode_bit_set(l, tn, v, dest, rule_idx, at); return
	case .Raw:
		if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil && int(ref.node) < len(ref.doc.nodes) {
			n := ref.doc.nodes[ref.node]; sb, eb := n.lo, n.lo + u64(n.n)
			if n.kind >= .Array && ref.doc.format != nil && ref.doc.format.close_end != nil { if ce, cok := ref.doc.format.close_end(ref.doc, ref.node); cok { eb = ce } } else if n.kind < .Array && ref.doc.format != nil && ref.doc.format.bounds != nil { head, tail := ref.doc.format.bounds(ref.doc.src, n); sb, eb = n.lo - u64(head), n.lo + u64(n.n) + u64(tail) }
			if sb <= eb && eb <= u64(len(ref.doc.src)) { raw_s, cerr := strings.clone(string(ref.doc.src[sb:eb]), l.allocator); if cerr != nil { l.oom = true; return }; (^typed.Raw)(dest)^ = typed.Raw(raw_s) }
		}
		return
	case .Value: cv, cerr := clone_rules_value(v, l.allocator, l.scratch); if cerr != nil { l.oom = true; return }; (^rules.Value)(dest)^ = cv; return
	}

	sk, text, owned := Scalar_Kind.Wrong, "", false
	if (tn.kind == .Cstring || tn.kind == .Number_Text) && (vk == .Null || is_empty_cell(v)) {
		sk = .Null
	} else if tn.kind == .Bool || tn.kind == .Bool_Wide {
		if vk == .True || vk == .False { sk = .True if vk == .True else .False } else if (cell || is_cell(v)) && vk == .String {
			if bs, bown, bok := rules.value_string(v, buf[:8], l.scratch); bok {
				if bs == "true" || bs == "false" { sk = .True if bs == "true" else .False }
				if bown { delete(bs, l.scratch) }
			}
		}
	} else if (tn.kind >= .I8 && tn.kind <= .F64) || tn.kind == .Number_Text || (tn.kind == .Enum && !l.plan.enums[tn.enum_idx].by_name) || ((tn.kind == .Decimal || tn.kind == .Time) && vk == .Number) {
		nf, nok: bool; text, owned, nok, nf = extract_number_text(l, v, buf[:], cell)
		if l.oom { if owned { delete(text, l.scratch) }; return }
		sk = .Non_Finite if nf else (.Number if nok else .Wrong)
	} else {
		sok: bool; text, owned, sok = extract_string(l, v, buf[:], cell)
		if l.oom { if owned { delete(text, l.scratch) }; return }
		if sok { sk = .String }
	}
	defer if owned { delete(text, l.scratch) }
	_ = decode_scalar_common(&env, tn, dest, rule_idx, not_null, at, sk, text)
}

@(private)
parse_int_decimal :: proc(tn: ^Type_Node, text: string, dest: rawptr) -> (small: Maybe(i64), kind: Error_Kind) {
	if !rules.valid_decimal_text(text) { return nil, .Wrong_Kind }
	d := rules.decimal_of(text); if !rules.integral(d) { return nil, .Wrong_Kind }
	lim := LIMITS[int(tn.kind) - int(Type_Kind.I8)]
	if rules.decimal_compare(d, rules.decimal_of(lim[0])) < 0 { return nil, .Below_Minimum }
	if rules.decimal_compare(d, rules.decimal_of(lim[1])) > 0 { return nil, .Above_Maximum }
	if tn.kind <= .I64 { iv, _ := rules.decimal_i64(d); small = iv; stream_store_int(uintptr(dest), u64(iv), tn.kind) } else {
		uv := u64(0); if iv, fits := rules.decimal_i64(d); fits && iv >= 0 { uv, small = u64(iv), iv } else { uv = decimal_u64(d) }
		stream_store_int(uintptr(dest), uv, tn.kind)
	}
	return small, .None
}

@(private)
parse_enum_text :: proc(ei: ^Enum_Info, size: int, text: string, dest: rawptr, allow_decimal: bool) -> Error_Kind {
	if ei.by_name {
		for name, i in ei.names { if name == text { store_enum_value(dest, size, ei.values[i]); return .None } }
		return .Not_A_Member
	}
	if allow_decimal {
		d := rules.decimal_of(text); if !rules.integral(d) { return .Wrong_Kind }
		if ei.is_unsigned {
			if !d.neg && rules.decimal_compare(d, rules.decimal_of("18446744073709551615")) <= 0 {
				uv := decimal_u64(d); for ev in ei.values { if u64(ev) == uv { store_enum_value(dest, size, i64(uv)); return .None } }
			}
		} else if iv, fits := rules.decimal_i64(d); fits {
			for ev in ei.values { if ev == iv { store_enum_value(dest, size, iv); return .None } }
		}
		return .Not_A_Member
	}
	if ei.is_unsigned {
		uv, ok := strconv.parse_u64_of_base(text, 10); if !ok { return .Wrong_Kind }
		for ev in ei.values { if u64(ev) == uv { store_enum_value(dest, size, i64(uv)); return .None } }
	} else {
		iv, ok := strconv.parse_i64_of_base(text, 10); if !ok { return .Wrong_Kind }
		for ev in ei.values { if ev == iv { store_enum_value(dest, size, iv); return .None } }
	}
	return .Not_A_Member
}

@(private)
parse_map_key_text :: proc(plan: ^Type_Plan, key_tn: ^Type_Node, text: string, dest: rawptr, allocator: runtime.Allocator) -> Error_Kind {
	#partial switch key_tn.kind {
	case .String:      s, err := strings.clone(text, allocator); if err != nil { return .No_Memory }; (^string)(dest)^ = s; return .None
	case .Cstring:     cs, err := strings.clone_to_cstring(text, allocator); if err != nil { return .No_Memory }; (^cstring)(dest)^ = cs; return .None
	case .Enum:        return parse_enum_text(&plan.enums[key_tn.enum_idx], key_tn.size, text, dest, false)
	case .I8 ..= .U64:
		// A key names an integer in one spelling only, so `01`, `+1` and `-0` name none.
		body := text[1:] if len(text) > 0 && text[0] == '-' else text
		if len(body) == 0 || body[0] < '0' || body[0] > '9' || (body[0] == '0' && (len(body) > 1 || len(body) < len(text))) { return .Wrong_Kind }
		_, k := parse_int_decimal(key_tn, text, dest); return k
	}
	return .Unsupported
}

@(private)
decode_map_key :: proc(l: ^Loader, key_tn: ^Type_Node, text: string, dest: rawptr, at: u64) -> bool {
	k := parse_map_key_text(l.plan, key_tn, text, dest, l.allocator)
	if k == .None { return true }
	if k == .No_Memory { l.oom = true; return false }
	return loader_fail(l, k, at, "", {key_tn.type, type_name_short(key_tn.ti)} if (k == .Wrong_Kind && key_tn.kind >= .I8 && key_tn.kind <= .U64) else {})
}

@(private)
decimal_u64 :: proc "contextless" (d: rules.Decimal) -> u64 {
	if d.head == "" || d.neg { return 0 }
	n := u64(0)
	for i in 0 ..< int(d.point) { ch := d.head[i] if i < len(d.head) else (d.tail[i - len(d.head)] if i - len(d.head) < len(d.tail) else u8('0')); n = n * 10 + u64(ch - '0') }
	return n
}

@(private)
store_enum_value :: proc(dest: rawptr, size: int, val: i64) { v := val; mem.copy(dest, &v, min(size, size_of(i64))) }

@(private)
decode_bit_set :: proc(l: ^Loader, tn: ^Type_Node, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64) {
	if rules.value_kind(v) != .Array { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "array"}); return }
	elems, ok := extract_array(v, l.scratch); if !ok { l.oom = true; return }
	if !check_count_leaf(l.plan, rule_idx, u64(len(elems)), false, at, l.steps[:], l.sink, &l.first, &l.oom, l.allocator, l.scratch, l.silent, l.secret_depth > 0) {
		l.fail_count += 1; if loader_stopped(l) { return }
	}
	bytes := ([^]u8)(dest)[:tn.size]; buf: [128]u8 = ---
	for elem, i in elems {
		if !push_oom(&l.oom, &l.steps, tape.Step(tape.Index(i))) { return }
		bit_val: i64; fail_kind := Error_Kind.None
		if tn.enum_idx >= 0 && l.plan.enums[tn.enum_idx].by_name {
			s, owned, sok := extract_string(l, elem, buf[:], false)
			if !sok { fail_kind = .Wrong_Kind } else {
				ei, found := &l.plan.enums[tn.enum_idx], false
				for name, k in ei.names { if name == s { bit_val, found = ei.values[k], true; break } }
				if !found { fail_kind = .Not_A_Member }
			}
			if owned { delete(s, l.scratch) }
		} else {
			ns, owned, nok, nf := extract_number_text(l, elem, buf[:], false)
			if nf { fail_kind = .Non_Finite } else if !nok { fail_kind = .Wrong_Kind } else {
				d := rules.decimal_of(ns); iv, fits := rules.decimal_i64(d)
				if !rules.integral(d) || !fits { fail_kind = .Not_A_Member } else if tn.enum_idx >= 0 {
					found := false; for ev in l.plan.enums[tn.enum_idx].values { if ev == iv { bit_val, found = iv, true; break } }; if !found { fail_kind = .Not_A_Member }
				} else if iv < tn.bit_lower || iv >= tn.bit_lower + i64(tn.count) { fail_kind = .Not_A_Member } else { bit_val = iv }
			}
			if owned { delete(ns, l.scratch) }
		}
		if fail_kind != .None { if !l.oom { _ = loader_fail(l, fail_kind, value_offset(elem)) }; pop(&l.steps); if loader_stopped(l) { return }; continue }
		pop(&l.steps)
		bit_idx := u64(bit_val - tn.bit_lower); bytes[bit_idx / 8] |= u8(1) << uint(bit_idx % 8)
	}
}

@(private)
decode_union_push :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, node_idx: i32, tn: ^Type_Node, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64, cell: bool) {
	u, vk := &l.plan.unions[tn.union_idx], rules.value_kind(v)
	if vk == .Null || is_empty_cell(v) {
		if !reads_attributes(l, node_idx, v) { if l.oom { return }; if u.no_nil { _ = loader_fail(l, .Wrong_Kind, at, "", {type = tn.type, text = "non-null"}) }; return }
		vk = .Object
	}
	if u.mode == .Tag && vk == .Object && u.tag_key != "" {
		text_lo := texts_mark(l)
		lo, ok := extract_object(l, v); if !ok { resize(&l.entries, lo); texts_restore(l, text_lo); return }
		buf: [128]u8 = ---
		for e in l.entries[lo:] {
			if e.key != u.tag_key { continue }
			ts, _, tok := extract_string(l, e.val, buf[:], e.cell); if !tok { break }
			for arm in u.arms {
				if !arm.is_struct || arm.name != ts { continue }
				// A struct arm reads the members found here, any other its own.
				listed := l.plan.nodes[arm.node].kind == .Struct; if !listed { resize(&l.entries, lo); texts_restore(l, text_lo) }
				push_arm(l, stack, node_idx, tn, u, arm, v, dest, rule_idx, at, false, tn.union_idx + 1, listed, lo, text_lo); return
			}
			break
		}
		resize(&l.entries, lo); texts_restore(l, text_lo)
		_ = loader_fail(l, .No_Arm, at); return
	}
	if u.mode == .Tag {
		first_match, kind_matches := -1, 0
		for arm, ai in u.arms { if arm_matches_kind(l.plan, arm.node, vk) { if first_match < 0 { first_match = ai }; kind_matches += 1 } }
		if kind_matches == 0 { _ = loader_fail(l, .No_Arm, at); return }
		if kind_matches == 1 { push_arm(l, stack, node_idx, tn, u, u.arms[first_match], v, dest, rule_idx, at, cell); return }
	}
	if key, keyed := arm_key(v, node_idx, rule_idx); keyed {
		if arm, known := l.arms[key]; known { union_chosen(l, stack, node_idx, tn, u, arm, v, dest, rule_idx, at, cell); return }
	}
	probe_buf, perr := runtime.mem_alloc(max(tn.size, 1), tn.align, l.scratch); if perr != nil { l.oom = true; return }
	if !push_oom(&l.oom, stack, Load_Frame{kind = .Union_Probe, node_idx = node_idx, val = v, dest = dest, field_rule_idx = rule_idx, at = at, flags = cell_flags(cell), idx = -1, fi = -1, val_buf = raw_data(probe_buf)}) { return }
	saved := Probe{first = l.first, sink = l.sink, allocator = l.allocator, fail_count = l.fail_count, frame = len(stack) - 1, steps = len(l.steps), secret_depth = l.secret_depth, observers = l.observers, entries = len(l.entries), texts = len(l.texts), seen = len(l.seen), cursors = len(l.cursors), depth = l.budget.depth, silent = l.silent}
	if !push_oom(&l.oom, &l.probes, saved) { return }
	l.first, l.sink, l.allocator, l.silent = {}, nil, l.scratch, true
}

// Steps the union probe on top of `stack`: counts the arm that just ran, starts the next one, or, once the arms
// decide, restores the loader and reads the value through the chosen arm.
@(private)
union_probe_next :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame) {
	top, p := &stack[len(stack) - 1], &l.probes[len(l.probes) - 1]
	tn := &l.plan.nodes[top.node_idx]; u := &l.plan.unions[tn.union_idx]
	if top.idx >= 0 && !p.failed { if top.fi < 0 { top.fi = i32(top.idx) }; top.hi += 1 }
	p.failed = false
	if top.hi == 0 || (u.mode == .One_Match && top.hi == 1) {
		// A null reaches a probe only as an element with attributes.
		vk := rules.value_kind(top.val); if vk == .Null { vk = .Object }
		for top.idx += 1; top.idx < len(u.arms); top.idx += 1 { if u.mode != .Tag || arm_matches_kind(l.plan, u.arms[top.idx].node, vk) { break } }
		if top.idx < len(u.arms) {
			mem.zero(top.val_buf, max(tn.size, 1))
			_ = push_oom(&l.oom, stack, Load_Frame{kind = .Node, node_idx = u.arms[top.idx].node, val = top.val, dest = top.val_buf, field_rule_idx = top.field_rule_idx, at = top.at, flags = top.flags & {.Cell}})
			return
		}
	}
	f := pop(stack); probe_restore(l, pop(&l.probes))
	arm := NO_ARM if f.hi == 0 else (MANY_ARMS if f.hi > 1 && u.mode == .One_Match else f.fi)
	if key, keyed := arm_key(f.val, f.node_idx, f.field_rule_idx); keyed {
		if _, merr := map_insert(&l.arms, key, arm); merr != nil { l.oom = true; return }
	}
	union_chosen(l, stack, f.node_idx, tn, u, arm, f.val, f.dest, f.field_rule_idx, f.at, .Cell in f.flags)
}

@(private)
probe_restore :: proc(l: ^Loader, p: Probe) { l.first, l.sink, l.allocator, l.silent, l.fail_count = p.first, p.sink, p.allocator, p.silent, p.fail_count }

// Drops what the failed arm of the innermost probe left on the stack, so that the probe tries its next arm. False
// when no probe is open, or when the load stops whatever an arm does.
@(private)
probe_unwind :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame) -> bool {
	if len(l.probes) == 0 || l.oom || l.budget.exceeded.kind != .None { return false }
	p := &l.probes[len(l.probes) - 1]
	resize(stack, p.frame + 1); resize(&l.steps, p.steps); resize(&l.entries, p.entries); resize(&l.texts, p.texts); resize(&l.seen, p.seen); resize(&l.cursors, p.cursors)
	l.first, l.allocator, l.secret_depth, l.observers, l.budget.depth, p.failed = {}, l.scratch, p.secret_depth, p.observers, p.depth, true
	return true
}

@(private)
arm_key :: proc "contextless" (v: rules.Value, union_node, rule_idx: i32) -> (Arm_Key, bool) {
	ref, is_ref := v.(rules.Node_Ref); if !is_ref || ref.doc == nil { return {}, false }
	return {ref.doc, ref.node, union_node, rule_idx}, true
}

// Reads `v` through the arm a probe chose. Inside a probe where no frame the probes pushed reads the decoded value,
// the arm stands as read, since its verdict is known.
@(private)
union_chosen :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, node_idx: i32, tn: ^Type_Node, u: ^Union_Info, arm: i32, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64, cell: bool) {
	switch arm {
	case NO_ARM:    _ = loader_fail(l, .No_Arm, at)
	case MANY_ARMS: _ = loader_fail(l, .Many_Arms, at)
	case:
		if len(l.probes) == 0 || l.observers > l.probes[0].observers { push_arm(l, stack, node_idx, tn, u, u.arms[arm], v, dest, rule_idx, at, cell); return }
		if tn.judged { _ = push_oom(&l.oom, stack, Load_Frame{kind = .Run_Judged, node_idx = node_idx, val = v}) }
	}
}

@(private)
push_arm :: proc(l: ^Loader, stack: ^[dynamic]Load_Frame, node_idx: i32, tn: ^Type_Node, u: ^Union_Info, arm: Union_Arm, v: rules.Value, dest: rawptr, rule_idx: i32, at: u64, cell: bool, tag := i32(0), listed := false, lo := 0, text_lo := i32(-1)) {
	if tn.judged && !push_oom(&l.oom, stack, Load_Frame{kind = .Run_Judged, node_idx = node_idx, val = v}) { return }
	// The tag goes first, so that a value the arm fails part way through is freed as that arm's.
	if u.tag_size > 0 { tv := arm.tag_value; mem.copy(rawptr(uintptr(dest) + u.tag_offset), &tv, u.tag_size) }
	_ = push_oom(&l.oom, stack, Load_Frame{kind = .Node, node_idx = arm.node, val = v, dest = dest, field_rule_idx = rule_idx, tag = tag, text_lo = text_lo, at = at, flags = cell_flags(cell) + ({.Listed} if listed else {}), lo = lo})
}

@(private)
arm_matches_kind :: proc(plan: ^Type_Plan, node_idx: i32, vk: rules.Value_Kind) -> bool {
	for cur := node_idx; cur >= 0; {
		tn := &plan.nodes[cur]
		#partial switch tn.kind {
		case .Maybe, .Ptr, .Custom:                             cur = tn.child; continue
		case .Struct, .Map:                                     return vk == .Object
		case .Slice, .Dynamic, .Array, .Fixed_List, .Bit_Set:   return vk == .Array
		case .Bool, .Bool_Wide:                                 return vk == .True || vk == .False
		case .I8 ..= .F64, .Number_Text:                        return vk == .Number
		case .Decimal, .Time:                                   return vk == .Number || vk == .String
		case .String, .Cstring, .Bytes, .Email, .Uuid, .Base64, .Hex: return vk == .String
		case .Enum:                                             return vk == .String if plan.enums[tn.enum_idx].by_name else vk == .Number
		case .Raw, .Value:                                      return true
		}
		break
	}
	return false
}

// Whether node `node_idx` reads an element with attributes and no content, as the struct or map they make.
@(private)
reads_attributes :: proc(l: ^Loader, node_idx: i32, v: rules.Value) -> bool {
	if !has_attributes(v) { return false }
	plan := l.plan
	n := len(plan.nodes)
	if node_idx < 0 || int(node_idx) >= n { return false }
	seen_inline: [4]u64
	seen_words := (n + 63) / 64
	seen: []u64
	if seen_words <= len(seen_inline) {
		seen = seen_inline[:seen_words]
	} else {
		var_seen, serr := make([]u64, seen_words, l.scratch)
		if serr != nil { l.oom = true; return false }
		seen = var_seen
	}
	stack_inline: [32]i32 = ---
	stack_n := 0
	stack_dyn: [dynamic]i32
	stack_dyn.allocator = l.scratch
	push_node :: proc(idx: i32, seen: []u64, inline: []i32, n: ^int, dyn: ^[dynamic]i32, oom: ^bool) -> bool {
		if idx < 0 { return true }
		word, bit := uint(idx) >> 6, u64(1) << (uint(idx) & 63)
		if seen[word] & bit != 0 { return true }
		seen[word] |= bit
		if cap(dyn^) == 0 {
			if n^ < len(inline) { inline[n^] = idx; n^ += 1; return true }
			if reserve(dyn, len(inline) * 2) != nil { oom^ = true; return false }
			if _, err := append(dyn, ..inline[:n^]); err != nil { oom^ = true; return false }
		}
		if _, err := append(dyn, idx); err != nil { oom^ = true; return false }
		return true
	}
	if !push_node(node_idx, seen, stack_inline[:], &stack_n, &stack_dyn, &l.oom) { return false }
	for {
		cur: i32
		if cap(stack_dyn) > 0 {
			if len(stack_dyn) == 0 { break }
			cur = pop(&stack_dyn)
		} else {
			if stack_n == 0 { break }
			stack_n -= 1; cur = stack_inline[stack_n]
		}
		tn := &plan.nodes[cur]
		#partial switch tn.kind {
		case .Maybe, .Ptr, .Custom:
			if !push_node(tn.child, seen, stack_inline[:], &stack_n, &stack_dyn, &l.oom) { return false }
		case .Struct, .Map:
			return true
		case .Union:
			for arm in plan.unions[tn.union_idx].arms {
				if !push_node(arm.node, seen, stack_inline[:], &stack_n, &stack_dyn, &l.oom) { return false }
			}
		}
	}
	return false
}

@(private)
run_node_judged :: proc(l: ^Loader, tn: ^Type_Node, unique: bool, v: rules.Value) -> bool {
	if l.judging == nil { return true }
	j := judged_of(l.judging, tn.type, unique); if j == nil && unique { j = judged_of(l.judging, tn.type, false) }; if j == nil { return true }
	return run_judged_on_value(j, v, l.policy, l.budget.limit, l.steps[:], l.sink, &l.first, &l.oom, &l.budget.exceeded, l.allocator, l.scratch, l.silent, l.secret_depth > 0)
}
