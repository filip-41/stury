// Document and value loading (`load_document`, `load_value`), scratch scope, budgets, extractors, and leaf decoding.
// Handles markup attributes/`#text`/`.Group`, DSV headers/inference, CBOR tags/bytes, >128-field structs, and rollback on error.
package model

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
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
		op, owned := "", false
		if !silent { op, owned = rules.operand_text_buf(leaf, fk, members, op_buf[:], scratch) }
		ok := record_failure(sink, first, oom, allocator, map_rules_kind(fk), at, steps, op, {}, silent, secret)
		if owned { delete(op, scratch) }
		if !ok { return false }
	}
	return false
}

@(private)
check_count_leaf :: proc(plan: ^Type_Plan, rule_idx: i32, n: u64, members: bool, at: u64, steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, allocator, scratch: runtime.Allocator, silent: bool, secret := false, max_only := false) -> bool {
	if rule_idx <= 0 { return true }
	leaf := &plan.leaves[rule_idx - 1]
	lo := u64(0) if max_only else (leaf.min_members if members else leaf.min_items)
	return emit_leaf_fails(leaf, rules.judge_count(n, lo, leaf.max_members if members else leaf.max_items), members, at, steps, sink, first, oom, allocator, scratch, silent, secret)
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
	// Partial-load context (`nil` for full loads): open container spine, trailing dangling key, and root `Fields_Set` capture.
	partial: ^Partial_Doc_Ctx,
}

@(private)
Partial_Doc_Ctx :: struct {
	open_nodes:          []tape.Node_Index,
	dangling_key:        string,
	dangling_key_at:     u64,
	has_dangling_key:    bool,
	root_complete:       ^Fields_Set,
	root_complete_alloc: runtime.Allocator,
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
	return record_failure(l.sink, &l.first, &l.oom, l.out, kind, at, l.steps[:], operand, want, l.silent, l.secret_depth > 0)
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
maybe_is_set :: proc(tn: ^Type_Node, ptr: rawptr) -> bool {
	if ptr == nil { return false }
	if tn.pure_maybe { return (^rawptr)(ptr)^ != nil }
	tag := u64(0); mem.copy(&tag, rawptr(uintptr(ptr) + tn.tag_offset), tn.tag_size)
	return tag != 0
}
