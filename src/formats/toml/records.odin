package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// The records of a TOML text. A TOML text is one table with no mark that ends it, so it holds no list of its own: under
// `.Concatenated` the one record is the whole text, and under `.Members` each member of the root table is a record,
// with its key, in the order the text first names them. A text of no bytes holds no record under `.Concatenated`.
// Under a path the records are the members of the table or the elements of the array it reaches. `.Lines`, and
// `.Elements` with no path, are refused, as no TOML text is a list of lines or a root array.

// The records of a text of a TOML spec, which `records_open` makes and each call of `records_validate`, `records_find`
// or `records_scan` reads in batches, as `tape.Records` says. Under `.Members` and `.Elements` the text is read whole
// at the first record into a tree in the records' allocator, which `tape.destroy_records` frees.
Records :: struct {
	using records:  tape.Records,
	spec:           Spec,
	held:           ^Parser, // under `.Members` and `.Elements`, the text read whole, nil before the first record
	member:         u32, // under `.Members` and `.Elements`, the child read next
	// Under `.Members` and `.Elements`, the walk's count of `Budget.steps`, which counts the containers of the text.
	steps:          u64,
	tree_allocator: runtime.Allocator, // where `held` lives: `hook.scratch` of the records' options
	tree_budget:    hook.Memory_Budget, // counts `held` against `Budget.memory`
}

// Opens the records of `src`, a text of `spec` framed as `framing`, each read under `opts`. Under `.Members` and
// `.Elements` the records are those of the container `path` reaches, the root table for none, as `tape.Records` says,
// a text with no value there holds no records and ends them with the verdict `validate` gives for it, and a value of
// another kind ends them with `tape.Bad_Option{"framing"}`. The budget's limits hold for each record, but
// `Budget.steps` under `.Members` and `.Elements`, which counts the containers of the whole text. Another format's options, `.Lines`, `.Elements` with no path, a `path` the framing does
// not take and a text in pieces under `.Members` or `.Elements` end the records with `tape.Bad_Option` before any is
// read. Under `.Concatenated` a text in pieces holds one record, the whole text, so no batch gives it before the last
// window, which must hold the text from its first byte.
records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Toml_1_1, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec, r.member, r.allocator = spec, NIL, context.allocator
	allowed := build.Framings{.Concatenated, .Members} if len(path) == 0 else build.Framings{.Concatenated, .Members, .Elements}
	_ = build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, allowed, {.Concatenated}, records_close)
	return
}

// Frees the tree the records `r` read their text into.
@(private = "file")
records_close :: proc(records: ^tape.Records) {
	r := (^Records)(records)
	if r.held != nil {
		parser_destroy(r.held)
		free(r.held, r.tree_allocator)
		r.held = nil
	}
}

// Reads the next records of `r` and judges each, as `validate` judges its bytes alone, and under `.Members` and
// `.Elements` as the child of the text it is, keeping in `out` those that do not read. Returns how many it filled, and
// fewer than `len(out)` once the records have ended, when `err` says why, nil at the text's end.
@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Toml_1_0: return records_validate_as(r, out, .Toml_1_0, true, allocator) if lax else records_validate_as(r, out, .Toml_1_0, false, allocator)
	case .Toml_1_1: return records_validate_as(r, out, .Toml_1_1, true, allocator) if lax else records_validate_as(r, out, .Toml_1_1, false, allocator)
	}
	return
}

// Reads the next records of `r` into `out`, and for each the first value `path` reaches in it into the same place of
// `answers`, with every offset from the text's first byte. The walk reads each record to its end whatever
// `read.stop_early` says, as the next starts there.
@(require_results)
records_find :: proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Toml_1_0: return records_find_as(r, path, out, answers, .Toml_1_0, true, read, allocator) if lax else records_find_as(r, path, out, answers, .Toml_1_0, false, read, allocator)
	case .Toml_1_1: return records_find_as(r, path, out, answers, .Toml_1_1, true, read, allocator) if lax else records_find_as(r, path, out, answers, .Toml_1_1, false, read, allocator)
	}
	return
}

// Reads the next records of `r` into `out`, and for each the document of its nodes the paths of `demand` reach into the
// same place of `docs`. The documents are in the records' block, valid until the next call or `tape.destroy_records`,
// as `tape.Record_Block` says.
@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	lax := r.opts.budget.steps != 0
	switch r.spec {
	case .Toml_1_0: return records_scan_as(r, demand, out, docs, .Toml_1_0, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Toml_1_0, false, read, allocator)
	case .Toml_1_1: return records_scan_as(r, demand, out, docs, .Toml_1_1, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Toml_1_1, false, read, allocator)
	}
	return
}

@(private = "file")
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^Records, _: runtime.Allocator) -> (u64, u64, bool) { return record_frame(r, S) }
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk { return record_walk(r, S, LAX, h, regs, a, ctx, hook.no_hook) }
	return build.records_validate_tree(r, out, &FORMATS[S], &RULES, caller, frame, walk)
}

@(private = "file")
records_find_as :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^Records, _: runtime.Allocator) -> (u64, u64, bool) { return record_frame(r, S) }
	walk :: #force_inline proc(r: ^Records, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk { return record_walk(r, S, LAX, h, regs, a, ctx, build.finder_key_skip_hook) }
	return build.records_find_tree(r, path, out, answers, &FORMATS[S], &RULES, read, caller, respell, frame, walk)
}

@(private = "file")
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^Records, _: runtime.Allocator) -> (u64, u64, bool) { return record_frame(r, S) }
	walk :: #force_inline proc(r: ^Records, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk { return record_walk(r, S, LAX, h, regs, a, ctx, build.scanner_key_skip_hook) }
	return build.records_scan_tree(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, true, node_bound, frame, walk, spelled_present)
}

// The next record's first byte and the text's end, or false once the records have ended. Otherwise the first
// record reads the text whole, and a fault in it ends the records with the fault `validate` gives for the text.
@(private = "file")
record_frame :: proc(r: ^Records, $S: Spec) -> (lo, cut: u64, ok: bool) {
	if r.framing == .Concatenated {
		return build.record_frame_concat(&r.records)
	}
	if r.at == .Done || (r.at == .Start && !members_open(r, S)) {
		return
	}
	if r.member == NIL {
		r.at = .Done
		return
	}
	m := &r.held.tree.nodes[r.member]
	r.key = key_token(m) if r.framing == .Members else {}
	lo = m.value.lo
	if m.meta.kind == .Scalar {
		head, _ := bounds(r.src, m.value)
		lo -= u64(head)
	}
	return lo, u64(len(r.src)), true
}

// Reads the text whole into the tree `r.held` and finds the container `r.path` reaches, false with the records ended
// when memory is refused, the text faults or holds no such container. The root takes a step, as each container does.
// Under a path with `Budget.steps` the records end first with the verdict `validate` gives, which the tree's containers
// counted in the walk's order give, as the containers outside the one reached are not walked.
@(private = "file")
members_open :: proc(r: ^Records, $S: Spec) -> bool {
	tree_allocator := hook.scratch(r.opts, r.allocator, &r.tree_budget)
	r.tree_allocator = tree_allocator
	context.allocator = tree_allocator
	r.at = .Open
	r.steps = tape.read_steps(r.opts)
	p, err := new(Parser, tree_allocator)
	if err != nil || p == nil {
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, err if err != nil else .Out_Of_Memory), .Done
		return false
	}
	r.held = p
	if !parser_init(p, r.src, S == .Toml_1_1, tape.read_depth(r.opts), u64(r.opts.budget.nodes), 0, tree_allocator) {
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, runtime.Allocator_Error.Out_Of_Memory), .Done
		return false
	}
	p.pos = text_start(r.src, 0)
	if !parse_rest(p, false) {
		_, walk_err, _ := hook.walk_error(p.fail, &RULES)
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, walk_err), .Done
		return false
	}
	is_tbl :: #force_inline proc "contextless" (t: ^Table_Tree, id: u32) -> bool { return t.nodes[id].meta.kind == .Table }
	is_arr :: #force_inline proc "contextless" (t: ^Table_Tree, id: u32) -> bool { return t.nodes[id].meta.kind == .Array }
	return build.tree_members_select(&r.records, &p.tree, &r.steps, &r.member, NIL, is_tbl, is_arr, find_child)
}

// Walks the next record for hook `h` from registers `regs`, and returns the walk's result and the record's end. False
// once the records have ended, as a fault in a record ends them with the fault.
@(private = "file")
record_walk :: proc(r: ^Records, $S: Spec, $LAX: bool, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (walked: build.Record_Walk) {
	if r.framing != .Concatenated {
		return member_walk(r, LAX, h, regs, allocator, on)
	}
	walk_one :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^H, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, S, LAX, rec.opts, hh, rg, a, c, on)
	}
	walk_none :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^hook.No_Hooks, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, S, LAX, rec.opts, hh, rg, a, c, hook.no_hook)
	}
	return build.record_walk_concat(&r.records, h, regs, allocator, ctx, walk_one, walk_none)
}

// Gives the hook the value of the root's member `r.member`, read from the tree, and moves to the next member.
@(private = "file")
member_walk :: proc(r: ^Records, $LAX: bool, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (walked: build.Record_Walk) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	context.allocator = allocator
	p := r.held
	id := r.member
	m := &p.tree.nodes[id]
	local: hook.Memory_Budget
	frames_buf: [INLINE_WALK_FRAMES]Frame = ---
	frames := frame_stack_inline(frames_buf[:], hook.scratch(r.opts, allocator, &local))
	defer frame_stack_destroy(&frames)
	w := Walk(H, LAX, C) {
		p      = p,
		hooks  = h,
		frames = &frames,
		levels = int(regs.c) + int(p.tree.deepest) + 1,
	}
	when LAX {
		w.steps[0] = r.steps
	}
	when .Rooms in C {
		w.rooms = hook.rooms_end(h)
	}
	hs := regs^
	res: hook.Walk_Result
	if m.meta.kind == .Scalar {
		_, tail := bounds(p.src, m.value)
		end := m.value.lo + u64(m.value.n) + u64(tail)
		res = hook.walk_result(end, 0)
		if give(&w, &hs, m.value, on) == .Stop {
			res = stopped(end)
		}
		when H == build.Builder {
			spelled_value(&w, m.value)
		}
	} else {
		t := tape.Token{lo = m.value.lo, kind = m.value.kind, spelling = m.value.spelling}
		a := give(&w, &hs, t, on)
		if !frame_push(&frames, frame_in(&p.tree, {}, id, t.lo)) {
			w.failed = true
			res = stopped(t.lo)
		} else if a != .Next {
			res, _ = enter(&w, &hs, a, t, false, on)
		} else {
			res, _ = run(&w, 0, &hs, on)
		}
	}
	regs^ = hs
	spelled_into(&w)
	walk_steps := w.steps[0] when LAX else u64(0)
	return build.member_walk_finish(&r.records, res, LAX, walk_steps, &r.steps, nil, &r.member, p.tree.nodes[id].next)
}
