package lua

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Framed record streams over a data-only Lua 5.4 config:
// - `.Concatenated`: whole file as one record (zero records for empty input).
// - `.Members`: each member of the root table (or table at `path`) with its key.
// - `.Elements`: each element of the root array (or array at `path`).

Records :: struct {
	using records:  tape.Records,
	spec:           Spec,
	held:           ^Parser,
	member:         u32,
	tree_allocator: runtime.Allocator,
	tree_budget:    hook.Memory_Budget,
}

records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Lua, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec = spec
	r.member = NIL
	r.allocator = context.allocator
	allowed := build.Framings{.Concatenated, .Members, .Elements}
	_ = build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, allowed, {}, records_close)
	return
}

@(private = "file")
records_close :: proc(records: ^tape.Records) {
	build.tree_records_close(records, Records, parser_destroy)
}

@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if tape.read_lax(r.opts) {
		return records_validate_as(r, out, true, allocator)
	}
	return records_validate_as(r, out, false, allocator)
}

@(require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if tape.read_lax(r.opts) {
		return records_next_as(r, out, true, allocator)
	}
	return records_next_as(r, out, false, allocator)
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	if tape.read_lax(r.opts) {
		return records_scan_as(r, demand, out, docs, true, read, allocator)
	}
	return records_scan_as(r, demand, out, docs, false, read, allocator)
}

@(private = "file")
members_open :: proc(r: ^Records) -> bool {
	when size_of(int) > size_of(u32) {
		if u64(len(r.src)) > u64(max(u32)) {
			r.err, r.at = runtime.Allocator_Error.Out_Of_Memory, .Done
			return false
		}
	}
	tree_alloc := hook.scratch(r.opts, r.allocator, &r.tree_budget)
	r.tree_allocator = tree_alloc
	r.at = .Open
	p, err := new(Parser, tree_alloc)
	if err != nil || p == nil {
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, err if err != nil else .Out_Of_Memory), .Done
		return false
	}
	if !parser_init(p, r.src, r.opts, tree_alloc, true) {
		parser_destroy(p)
		free(p, tree_alloc)
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, .Out_Of_Memory), .Done
		return false
	}
	if !parse_all(p, false) {
		at, ferr, _ := hook.walk_error(p.fail, &RULES)
		parser_destroy(p)
		free(p, tree_alloc)
		r.err, r.at = hook.memory_budget_error(&r.tree_budget, ferr), .Done
		_ = at
		return false
	}
	r.held = p
	cur := p.tree.root_id
	for step in r.path {
		nd := &p.tree.nodes[cur]
		switch s in step {
		case tape.Name:
			if nd.value.kind != .Object {
				r.at = .Done
				return false
			}
			next := NIL
			wt := tape.Token{lo = 0, n = u32(len(s)), kind = .String, role = .Key}
			for c := nd.first; c != NIL; c = p.tree.nodes[c].next {
				ck := p.tree.nodes[c].key
				if ck.role == .Key && same_text(p.src, ck, transmute([]u8)string(s), wt) {
					next = c
					if r.opts.dups == .First {
						break
					}
				}
			}
			if next == NIL {
				r.at = .Done
				return false
			}
			cur = next
		case tape.Index:
			if nd.value.kind != .Array || s < 0 {
				r.at = .Done
				return false
			}
			idx := int(s)
			c := nd.first
			for i := 0; i < idx && c != NIL; i += 1 {
				c = p.tree.nodes[c].next
			}
			if c == NIL {
				r.at = .Done
				return false
			}
			cur = c
		case tape.All, tape.Slice, tape.Descend:
			records_close(&r.records)
			r.err, r.at = tape.Bad_Option{"path"}, .Done
			return false
		}
	}
	target := &p.tree.nodes[cur]
	if (r.framing == .Members && target.value.kind != .Object) ||
	   (r.framing == .Elements && target.value.kind != .Array) {
		records_close(&r.records)
		r.err, r.at = tape.Bad_Option{"framing"}, .Done
		return false
	}
	r.member = target.first
	return true
}

@(private = "file")
record_frame :: proc(r: ^Records, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	if r.framing == .Concatenated {
		return build.record_frame_concat(&r.records)
	}
	if r.at == .Done || (r.at == .Start && !members_open(r)) {
		return
	}
	if r.member == NIL {
		r.at = .Done
		return
	}
	m := &r.held.tree.nodes[r.member]
	r.key = m.key if r.framing == .Members else {}
	lo = m.value.lo
	if m.value.kind < .Array {
		head, _ := bounds(r.src, m.value)
		lo -= u64(head)
	}
	return lo, u64(len(r.src)), true
}

@(private = "file")
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate_tree(r, out, &FORMATS[.Lua], &RULES, caller, record_frame, walk)
}

@(private = "file")
records_next_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_next_tree(r, out, &FORMATS[.Lua], &RULES, caller, record_frame, walk)
}

@(private = "file")
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, LAX, h, regs, a, ctx, build.scanner_key_skip_hook)
	}
	return build.records_scan_tree(r, demand, out, docs, &FORMATS[.Lua], &RULES, read, caller, false, node_bound, record_frame, walk, build.spelled_present)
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
) -> build.Record_Walk {
	if r.framing != .Concatenated {
		p := r.held
		id := r.member
		m := &p.tree.nodes[id]
		end, err, tol := walk_tree_node(p, id, LAX, r.opts, h, regs, r.tree_allocator, &r.tree_budget, ctx, on)
		r.member = m.next
		hi := end
		if m.value.kind < .Array {
			_, tail := bounds(r.src, m.value)
			hi = m.value.lo + u64(m.value.n) + u64(tail)
		}
		res: hook.Walk_Result
		if err != nil {
			if ex, is_ex := err.(tape.Exceeded); is_ex {
				code := hook.WALK_STEPS if ex.kind == .Steps else (hook.WALK_NODES if ex.kind == .Nodes else hook.WALK_TOO_DEEP)
				res = hook.walk_result(ex.at, code)
			} else if _, is_oom := err.(runtime.Allocator_Error); is_oom {
				res = hook.walk_result(end, hook.WALK_NO_MEMORY)
			} else {
				res = hook.bad(int(end), .Bad_Char, Detail.Bad_Syntax)
			}
		} else {
			res = hook.walk_result(hi, 0)
		}
		r.pos, r.at = hi, .After
		return {res = res, hi = hi, tolerated = tol, ok = true}
	}
	walk_one :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^H, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, LAX, rec.opts, hh, rg, a, c, on)
	}
	walk_none :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^hook.No_Hooks, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, LAX, rec.opts, hh, rg, a, c, hook.no_hook)
	}
	return build.record_walk_concat(&r.records, h, regs, allocator, ctx, walk_one, walk_none)
}
