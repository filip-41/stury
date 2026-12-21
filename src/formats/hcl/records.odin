package hcl

import "base:intrinsics"
import "base:runtime"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Framed record iteration over an HCL2 document:
// - `.Concatenated`: one record for the entire document (empty input yields 0 records).
// - `.Members`: each member of the root object (or container at `path`) with its key.
// - `.Elements` (with `path`): each element of the array at `path`.

Records :: struct {
	using records:  tape.Records,
	held:           ^Parser,
	member:         u32,
	steps:          u64,
	tree_allocator: runtime.Allocator,
	tree_budget:    hook.Memory_Budget,
}

records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Hcl, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.member, r.allocator = NIL, context.allocator
	allowed := build.Framings{.Concatenated, .Members} if len(path) == 0 else build.Framings{.Concatenated, .Members, .Elements}
	_ = build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, allowed, {.Concatenated}, records_close)
	return
}

@(private = "file")
records_close :: proc(records: ^tape.Records) {
	build.tree_records_close(records, Records, parser_destroy)
}

@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	return records_validate_as(r, out, true, allocator) if r.opts.budget.steps != 0 else records_validate_as(r, out, false, allocator)
}

@(require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> (n: int) {
	return records_next_as(r, out, true, allocator) if r.opts.budget.steps != 0 else records_next_as(r, out, false, allocator)
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> (n: int) {
	return records_scan_as(r, demand, out, docs, true, read, allocator) if r.opts.budget.steps != 0 else records_scan_as(r, demand, out, docs, false, read, allocator)
}

@(private = "file")
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate_tree(r, out, &FORMATS[.Hcl], &RULES, caller, record_frame, walk)
}

@(private = "file")
records_next_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_next_tree(r, out, &FORMATS[.Hcl], &RULES, caller, record_frame, walk)
}

@(private = "file")
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, LAX, h, regs, a, ctx, build.scanner_key_skip_hook)
	}
	return build.records_scan_tree(r, demand, out, docs, &FORMATS[.Hcl], &RULES, read, caller, true, build.default_node_bound, record_frame, walk, spelled_present)
}

@(private = "file")
record_frame :: proc(r: ^Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	scalar_lo :: #force_inline proc "contextless" (src: []u8, v: tape.Token) -> u64 {
		lo, _ := hcl_value_span(src, v)
		return lo
	}
	return build.tree_record_frame(r, NIL, members_open, key_token, scalar_lo)
}

@(private = "file")
members_open :: proc(r: ^Records) -> bool {
	init_fn :: #force_inline proc(r: ^Records, p: ^Parser, a: runtime.Allocator) -> bool {
		return parser_init(p, r.src, tape.read_depth(r.opts), u64(r.opts.budget.nodes), r.opts.seed, a, pre_size = (r.opts.budget.memory == 0))
	}
	parse_fn :: #force_inline proc(p: ^Parser) -> bool { return parse_all(p, false) }
	is_obj :: #force_inline proc "contextless" (t: ^Hcl_Tree, id: u32) -> bool { return t.nodes[id].meta.kind == .Object }
	is_arr :: #force_inline proc "contextless" (t: ^Hcl_Tree, id: u32) -> bool { return t.nodes[id].meta.kind == .Array }
	return build.tree_members_open(r, &RULES, NIL, Parser, records_close, init_fn, parse_fn, is_obj, is_arr, find_child_str)
}

@(private = "file")
record_walk :: proc(
	r: ^Records,
	$LAX: bool,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (walked: build.Record_Walk) {
	if r.framing != .Concatenated {
		return member_walk(r, LAX, h, regs, allocator, on)
	}
	walk_one :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^H, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, LAX, rec.opts, hh, rg, a, c, on)
	}
	walk_none :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^hook.No_Hooks, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, LAX, rec.opts, hh, rg, a, c, hook.no_hook)
	}
	return build.record_walk_concat(&r.records, h, regs, allocator, ctx, walk_one, walk_none)
}

@(private = "file")
member_walk :: proc(
	r: ^Records,
	$LAX: bool,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> build.Record_Walk {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	W :: Walk(H, LAX, C)
	scalar_end :: #force_inline proc "contextless" (src: []u8, v: tape.Token) -> u64 { _, end := hcl_value_span(src, v); return end }
	frame_root :: #force_inline proc "contextless" (_: ^Hcl_Tree, id: u32, lo: u64) -> Walk_Frame { return Walk_Frame{node = id, last = NIL, end = lo} }
	give_fn :: #force_inline proc(w: ^W, hs: ^hook.Regs, tok: tape.Token) -> hook.Action { return give(w, hs, tok, on) }
	enter_fn :: #force_inline proc(w: ^W, hs: ^hook.Regs, a: hook.Action, tok: tape.Token) -> (hook.Walk_Result, bool) { return enter(w, hs, a, tok, false, on) }
	run_fn :: #force_inline proc(w: ^W, floor: int, hs: ^hook.Regs) -> (hook.Walk_Result, tape.Token) { return run(w, floor, hs, on) }
	stack_init :: #force_inline proc "contextless" (buf: []Walk_Frame, a: runtime.Allocator) -> config.Frame_Stack(Walk_Frame) { return config.frame_stack_inline(buf, a) }
	stack_destroy :: #force_inline proc(fs: ^config.Frame_Stack(Walk_Frame)) { config.frame_stack_destroy(fs) }
	return build.tree_member_walk(r, LAX, INLINE_WALK_FRAMES, Walk_Frame, W, h, regs, allocator, stack_init, stack_destroy, scalar_end, frame_root, give_fn, enter_fn, run_fn)
}
