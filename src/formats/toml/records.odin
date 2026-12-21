package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// The records of a TOML text. A TOML text is one table with no mark that ends it, so it holds no list of its own: under
// `.Concatenated` the one record is the whole text, and under `.Members` each member of the root table is a record,
// with its key, in the order the text first names them. A text of no bytes holds no record under `.Concatenated`.
// Under a path the records are the members of the table or the elements of the array it reaches. `.Lines`, and
// `.Elements` with no path, are refused, as no TOML text is a list of lines or a root array.

// The records of a text of a TOML spec, which `records_open` makes and each call of `records_validate`, `records_next`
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
	tree_budget:    hook.Memory_Budget, // counts `held` against `Budget.memory`; do not move `r` by value after `members_open`
}

// Opens the records of `src`, a text of `spec` framed as `framing`, each read under `opts`. Under `.Members` and
// `.Elements` the records are those of the container `path` reaches, the root table for none, as `tape.Records` says,
// a text with no value there holds no records and ends them with the verdict `validate` gives for it, and a value of
// another kind ends them with `tape.Bad_Option{"framing"}`. The budget's limits hold for each record, but
// `Budget.steps` under `.Members` and `.Elements`, which counts the containers of the whole text. Another format's options, `.Lines`, `.Elements` with no path, a `path` the framing does
// not take and a text in pieces under `.Members` or `.Elements` end the records with `tape.Bad_Option` before any is
// read. Under `.Concatenated` a text in pieces holds one record, the whole text, so no batch gives it before the last
// window, which must hold the text from its first byte. Pathed `records_open` and `records_scan` refuse `dups = .All`.
records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Toml_1_1, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec, r.member, r.allocator = spec, NIL, context.allocator
	allowed := build.Framings{.Concatenated, .Members} if len(path) == 0 else build.Framings{.Concatenated, .Members, .Elements}
	_ = build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, allowed, {.Concatenated}, records_close)
	return
}

// Frees the tree the records `r` read their text into.
@(private = "file")
records_close :: proc(records: ^tape.Records) {
	build.tree_records_close(records, Records, parser_destroy)
}

// Reads the next records of `r` and judges each, as `validate` judges its bytes alone, and under `.Members` and
// `.Elements` as the child of the text it is, keeping in `out` those that do not read. Returns how many it filled, and
// fewer than `len(out)` once the records have ended, when `err` says why, nil at the text's end.
@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	if r.spec > max(Spec) {
		return 0
	}
	return records_validate_as(r, out, true, allocator) if r.opts.budget.steps != 0 else records_validate_as(r, out, false, allocator)
}

// Reads the next records of `r` into `out`, with every offset from the text's first byte.
@(require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	if r.spec > max(Spec) {
		return 0
	}
	return records_next_as(r, out, true, allocator) if r.opts.budget.steps != 0 else records_next_as(r, out, false, allocator)
}

// Reads the next records of `r` into `out`, and for each the document of its nodes the paths of `demand` reach into the
// same place of `docs`. The documents are in the records' block, valid until the next call or `tape.destroy_records`,
// as `tape.Record_Block` says.
@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	if r.spec > max(Spec) {
		return 0
	}
	return records_scan_as(r, demand, out, docs, true, read, allocator) if r.opts.budget.steps != 0 else records_scan_as(r, demand, out, docs, false, read, allocator)
}

@(private = "file")
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk { return record_walk(r, LAX, h, regs, a, ctx, hook.no_hook) }
	return build.records_validate_tree(r, out, &FORMATS[r.spec], &RULES, caller, record_frame, walk)
}

@(private = "file")
records_next_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk { return record_walk(r, LAX, h, regs, a, ctx, hook.no_hook) }
	return build.records_next_tree(r, out, &FORMATS[r.spec], &RULES, caller, record_frame, walk)
}

@(private = "file")
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk { return record_walk(r, LAX, h, regs, a, ctx, build.scanner_key_skip_hook) }
	return build.records_scan_tree(r, demand, out, docs, &FORMATS[r.spec], &RULES, read, caller, true, build.default_node_bound, record_frame, walk, spelled_present)
}

// The next record's first byte and the text's end, or false once the records have ended. Otherwise the first
// record reads the text whole, and a fault in it ends the records with the fault `validate` gives for the text.
@(private = "file")
record_frame :: proc(r: ^Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	scalar_lo :: #force_inline proc "contextless" (src: []u8, v: tape.Token) -> u64 {
		head, _ := bounds(src, v)
		return v.lo - u64(head)
	}
	return build.tree_record_frame(r, NIL, members_open, key_token, scalar_lo)
}

// Reads the text whole into the tree `r.held` and finds the container `r.path` reaches, false with the records ended
// when memory is refused, the text faults or holds no such container. The root takes a step, as each container does.
// Under a path with `Budget.steps` the records end first with the verdict `validate` gives, which the tree's containers
// counted in the walk's order give, as the containers outside the one reached are not walked.
@(private = "file")
members_open :: proc(r: ^Records) -> bool {
	init_fn :: #force_inline proc(r: ^Records, p: ^Parser, a: runtime.Allocator) -> bool {
		return parser_init(p, r.src, r.spec == .Toml_1_1, tape.read_depth(r.opts), u64(r.opts.budget.nodes), 0, a, u64(r.opts.budget.memory), r.opts.seed)
	}
	parse_fn :: #force_inline proc(p: ^Parser) -> bool { return parse_rest(p, false) }
	is_tbl :: #force_inline proc "contextless" (t: ^Table_Tree, id: u32) -> bool { return t.nodes[id].meta.kind == .Table }
	is_arr :: #force_inline proc "contextless" (t: ^Table_Tree, id: u32) -> bool { return t.nodes[id].meta.kind == .Array }
	return build.tree_members_open(r, &RULES, NIL, Parser, records_close, init_fn, parse_fn, is_tbl, is_arr, find_child)
}

// Walks the next record for hook `h` from registers `regs`, and returns the walk's result and the record's end. False
// once the records have ended, as a fault in a record ends them with the fault.
@(private = "file")
record_walk :: proc(r: ^Records, $LAX: bool, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (walked: build.Record_Walk) {
	if r.framing != .Concatenated {
		return member_walk(r, LAX, h, regs, allocator, on)
	}
	walk_one :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^H, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, container_of(rec, Records, "records").spec, LAX, rec.opts, hh, rg, a, c, on)
	}
	walk_none :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^hook.No_Hooks, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, container_of(rec, Records, "records").spec, LAX, rec.opts, hh, rg, a, c, hook.no_hook)
	}
	return build.record_walk_concat(&r.records, h, regs, allocator, ctx, walk_one, walk_none)
}

// Gives the hook the value of the root's member `r.member`, read from the tree, and moves to the next member.
@(private = "file")
member_walk :: proc(r: ^Records, $LAX: bool, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> build.Record_Walk {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	W :: Walk(H, LAX, C)
	scalar_end :: #force_inline proc "contextless" (src: []u8, v: tape.Token) -> u64 { _, tail := bounds(src, v); return v.lo + u64(v.n) + u64(tail) }
	frame_root :: #force_inline proc "contextless" (t: ^Table_Tree, id: u32, lo: u64) -> Frame { return frame_in(t, {}, id, lo) }
	give_fn :: #force_inline proc(w: ^W, hs: ^hook.Regs, tok: tape.Token) -> hook.Action { return give(w, hs, tok, on) }
	enter_fn :: #force_inline proc(w: ^W, hs: ^hook.Regs, a: hook.Action, tok: tape.Token) -> (hook.Walk_Result, bool) { return enter(w, hs, a, tok, false, on) }
	run_fn :: #force_inline proc(w: ^W, floor: int, hs: ^hook.Regs) -> (hook.Walk_Result, tape.Token) { return run(w, floor, hs, on) }
	stack_init :: #force_inline proc "contextless" (buf: []Frame, a: runtime.Allocator) -> config.Frame_Stack(Frame) { return config.frame_stack_inline(buf, a) }
	stack_destroy :: #force_inline proc(fs: ^config.Frame_Stack(Frame)) { config.frame_stack_destroy(fs) }
	return build.tree_member_walk(r, LAX, INLINE_WALK_FRAMES, Frame, W, h, regs, allocator, stack_init, stack_destroy, scalar_end, frame_root, give_fn, enter_fn, run_fn)
}
