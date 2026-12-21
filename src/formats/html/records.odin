package html

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// The records of an HTML5 text (`.Concatenated` and `.Members`; `.Lines`/`.Seq`/`.Elements` refused).

Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	held:          tape.Document,
	scan_late:     ^Late_Attrs,
	has_held:      bool,
	held_path:     ops_build.Held_Path,
}

records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Html, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec, r.allocator = spec, context.allocator
	_ = ops_build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, {.Concatenated, .Members}, {.Concatenated}, records_close)
	return
}

@(private)
records_close :: proc(records: ^tape.Records) {
	r := (^Records)(records)
	if r.has_held { tape.destroy(&r.held); r.has_held = false }
	ops_build.held_path_destroy(&r.held_path)
}

@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	lax := tape.read_lax(r.opts)
	switch r.spec {
	case .Html:     return records_validate_as(r, out, .Html, true, allocator) if lax else records_validate_as(r, out, .Html, false, allocator)
	case .Fragment: return records_validate_as(r, out, .Fragment, true, allocator) if lax else records_validate_as(r, out, .Fragment, false, allocator)
	}
	return 0
}

@(require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	lax := tape.read_lax(r.opts)
	switch r.spec {
	case .Html:     return records_next_as(r, out, .Html, true, allocator) if lax else records_next_as(r, out, .Html, false, allocator)
	case .Fragment: return records_next_as(r, out, .Fragment, true, allocator) if lax else records_next_as(r, out, .Fragment, false, allocator)
	}
	return 0
}

@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	lax := tape.read_lax(r.opts)
	switch r.spec {
	case .Html:     return records_scan_as(r, demand, out, docs, .Html, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Html, false, read, allocator)
	case .Fragment: return records_scan_as(r, demand, out, docs, .Fragment, true, read, allocator) if lax else records_scan_as(r, demand, out, docs, .Fragment, false, read, allocator)
	}
	return 0
}

@(private)
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) { return html_record_frame(container_of(r, Records, "records"), S, a) }
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, _: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> ops_build.Record_Walk {
		return html_record_walk(container_of(r, Records, "records"), lo, cut, S, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return ops_build.records_validate(r, out, &FORMATS[S], &RULES, caller, frame, walk)
}

@(private)
records_next_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $S: Spec, $LAX: bool, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) { return html_record_frame(container_of(r, Records, "records"), S, a) }
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, _: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> ops_build.Record_Walk {
		return html_record_walk(container_of(r, Records, "records"), lo, cut, S, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return ops_build.records_next(r, out, &FORMATS[S], &RULES, caller, frame, walk)
}

@(private)
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $S: Spec, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	late: Late_Attrs
	late_local: hook.Memory_Budget
	want_late := r.framing == .Concatenated && demand != nil && demand.facts
	if want_late {
		late_attrs_init(&late, hook.scratch(r.opts, caller, &late_local))
		r.scan_late = &late
	}
	defer {
		r.scan_late = nil
		if want_late {
			late_attrs_destroy(&late)
		}
	}
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) { return html_record_frame(container_of(r, Records, "records"), S, a) }
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, _: bool, h: ^ops_build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> ops_build.Record_Walk {
		h.scattered = r.opts.pieces != nil
		if h.scattered { h.hold_from = lo }
		return html_record_walk(container_of(r, Records, "records"), lo, cut, S, LAX, h, regs, a, ctx, ops_build.scanner_key_skip_hook)
	}
	n := ops_build.records_scan(r, demand, out, docs, &FORMATS[S], &RULES, read, caller, nil, node_bound, frame, walk)
	if want_late {
		if late_local.refused {
			if n > 0 && out[0].err != nil {
				out[0].err = hook.memory_budget_error(&late_local, out[0].err)
			}
			if r.err != nil {
				r.err = hook.memory_budget_error(&late_local, r.err)
			}
		} else if n > 0 && out[0].err == nil && late_attrs_has(&late) {
			if lerr := finish_scan_doc(&docs[0], r.opts, nil, &late, &late_local); lerr != nil {
				out[0].err = lerr
				docs[0] = {}
				if r.err == nil {
					r.err = lerr
				}
			}
		}
	}
	if r.framing == .Members && r.has_held && r.held.ext != nil {
		for k in 0 ..< n {
			v_idx := find_member_val(r, out[k])
			if out[k].err == nil && v_idx != tape.NO_NODE {
				if serr := subdoc_state(&r.held, &docs[k], v_idx, tape.node_after(&r.held, v_idx) - v_idx, docs[k].allocator); serr != nil && r.err == nil { r.err = serr }
			}
		}
	}
	return n
}

@(private)
find_member_val :: proc "contextless" (r: ^Records, rec: tape.Record) -> tape.Node_Index {
	return ops_build.held_path_find(&r.held_path, &r.held, rec.key, rec.lo)
}

@(private)
html_record_frame :: proc(r: ^Records, $S: Spec, _: runtime.Allocator) -> (lo, cut: u64, ok: bool) {
	if r.at == .Done { return }
	if r.framing == .Concatenated {
		if p := r.opts.pieces; p != nil && !p.last { r.at, r.pos = .Open, 0; return }
		r.at = .Done
		if r.pos >= u64(len(r.src)) { return }
		return r.pos, u64(len(r.src)), true
	}
	if r.at == .Start && !open_members(r, S) { return }
	item, has := ops_build.held_path_next(&r.held_path, &r.held)
	if !has { r.err, r.at = r.held_path.end_err, .Done; return }
	r.key = item.key
	val := r.held.nodes[item.value]
	hi, has_end := close_end(&r.held, item.value)
	if !has_end || val.kind <= .Plain { hi = val.lo + u64(val.n) }
	return val.lo, max(val.lo, hi), true
}

@(private)
open_members :: proc(r: ^Records, $S: Spec) -> bool {
	build_opts := r.opts
	build_opts.dups = .Refuse if r.opts.dups == .Refuse else .All
	doc, err := build_as_inner(r.src, S, build_opts, {}, r.allocator)
	if err != nil { r.err, r.at = err, .Done; return false }
	r.held, r.has_held = doc, true
	if !ops_build.held_path_open(&r.held_path, &r.held, &RULES, .Members, tape.read_dups(&FORMATS[S], r.opts.dups), r.path, r.allocator, solo_text = true) {
		r.err, r.at = r.held_path.end_err, .Done
		return false
	}
	r.at = .Open
	return true
}

@(private)
html_record_walk :: proc(
	r: ^Records, lo, cut: u64, $S: Spec, $LAX: bool, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> ops_build.Record_Walk {
	if r.framing == .Concatenated {
		res, tolerated := walk_tree_res(r.src, .Fragment if S == .Fragment else .Document, r.opts, {}, lo, LAX, h, regs, allocator, ctx, on, nil, r.scan_late)
		r.pos = u64(len(r.src))
		return {res = res, hi = r.pos, tolerated = tolerated, ok = true}
	}
	v := r.held_path.cur_val
	if v == tape.NO_NODE || int(v) >= len(r.held.nodes) { return {res = hook.walk_result(lo, 0), hi = cut, ok = true} }
	return {res = emit_held_member(&r.held, v, h, regs, allocator, on), hi = cut, ok = true}
}

@(private = "file")
Held_Open :: struct { node, end: tape.Node_Index, tag, end_lo: u64 }

@(private = "file")
Held_Replay :: struct($H: typeid) {
	doc:         ^tape.Document,
	h:           ^H,
	regs:        ^hook.Regs,
	mute, keep:  u64,
	mute_end, skip_value, keep_stubs: bool,
	open_depth, held_levels: int,
	rooms:       uintptr,
}

@(private = "file")
held_send :: #force_inline proc(st: ^Held_Replay($H), tok: tape.Token, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Action, hook.Walk_Result, bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when .Keeps in C {
		if st.keep != 0 {
			when .Levels in C {
				if tok.kind == .Object && !ensure_levels(st.h, st.regs, st.open_depth, &st.held_levels, &st.rooms, true, tok.lo) {
					return .Stop, hook.walk_result(tok.lo, hook.WALK_NO_MEMORY), true
				}
			}
			ia, oom := keeps_deliver(st.h, st.regs, tok, st.keep_stubs)
			if oom { return .Stop, hook.walk_result(tok.lo, hook.WALK_NO_MEMORY), true }
			if ia == .Stop { return .Stop, hook.walk_result(tok.lo, hook.WALK_STOPPED), true }
			return ia, 0, false
		}
	}
	when .Rooms in C {
		if tok.kind != .End && tok.role <= .Key && uintptr(st.regs.a) == st.rooms {
			if !hook.rooms_grow(st.h, st.regs, tok.lo) { return .Stop, hook.walk_result(tok.lo, hook.WALK_NO_MEMORY), true }
			st.rooms = hook.rooms_end(st.h)
		}
	}
	a: hook.Action
	st.regs^, a = on(st.h, st.regs^, tok)
	if a == .Stop { return .Stop, hook.walk_result(tok.lo, hook.WALK_STOPPED), true }
	return a, 0, false
}

@(private = "file")
held_close_container :: proc(st: ^Held_Replay($H), op: Held_Open, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action)) -> (hook.Walk_Result, bool) {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	for f in tape.facts_of(st.doc, op.node) {
		if f.kind != .Comment_Foot && f.kind != .Instruction_Foot { continue }
		when .Skips in C { if st.mute != 0 { continue } }
		ft := tape.Token{lo = f.lo, n = f.n, kind = .Plain, role = tape.Role(u8(f.kind) + u8(tape.Role.Comment)), spelling = f.spelling}
		if _, r, stop := held_send(st, ft, on); stop { return r, true }
	}
	end_tok := tape.Token{lo = op.end_lo, kind = .End, role = .Value}
	when .Skips in C {
		if st.mute == op.tag {
			st.mute = 0
			if st.mute_end { st.mute_end = false; return 0, false }
		} else if st.mute != 0 {
			return 0, false
		}
	}
	when .Keeps in C {
		if st.keep == op.tag {
			if _, r, stop := held_send(st, end_tok, on); stop { return r, true }
			st.keep, st.keep_stubs = 0, false
			when .Rooms in C { st.rooms = hook.rooms_end(st.h) }
			when .Levels in C { st.held_levels = hook.levels_held(st.h) }
		}
	}
	st.open_depth -= 1
	_, r, stop := held_send(st, end_tok, on)
	return r, stop
}

@(private)
emit_held_member :: proc(
	doc: ^tape.Document, root_val: tape.Node_Index, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> hook.Walk_Result {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	end := tape.node_after(doc, root_val)
	open_ends: [dynamic]Held_Open
	open_ends.allocator = allocator
	defer delete(open_ends)

	st := Held_Replay(H){doc = doc, h = h, regs = regs}
	when .Rooms in C { st.rooms = hook.rooms_end(h) }
	when .Levels in C { st.held_levels = hook.levels_held(h) }

	fi := 0
	for fi < len(doc.facts) && doc.facts[fi].node < root_val { fi += 1 }

	for i := root_val; i < end; i += 1 {
		for len(open_ends) > 0 && open_ends[len(open_ends) - 1].end == i {
			if r, stop := held_close_container(&st, pop(&open_ends), on); stop { return r }
		}
		nd := doc.nodes[i]
		is_container := nd.kind > .Plain
		for fi < len(doc.facts) && doc.facts[fi].node == i {
			f := doc.facts[fi]; fi += 1
			if is_container && (f.kind == .Comment_Foot || f.kind == .Instruction_Foot) { continue }
			when .Skips in C { if st.mute != 0 { continue } }
			ft_kind := tape.Kind(transmute(u8)f.marks) if f.kind == .Attribute else .Plain
			ft := tape.Token{lo = f.lo, n = f.n, kind = ft_kind, role = tape.Role(u8(f.kind) + u8(tape.Role.Comment)), spelling = f.spelling}
			if _, r, stop := held_send(&st, ft, on); stop { return r }
		}
		tok, end_idx, end_lo := nd, tape.NO_NODE, nd.lo
		if is_container {
			tok.n, tok.spelling, end_idx = 0, 0, i + tape.Node_Index(nd.n)
			if ce, has_ce := close_end(doc, i); has_ce { end_lo = ce }
		}
		open_tag := u64(i) + 1
		when .Skips in C {
			if st.mute != 0 {
				if is_container {
					if _, err := append(&open_ends, Held_Open{i, end_idx, open_tag, end_lo}); err != nil { return hook.walk_result(nd.lo, hook.WALK_NO_MEMORY) }
				}
				continue
			}
			if st.skip_value && tok.role == .Value {
				st.skip_value = false
				if is_container {
					if _, err := append(&open_ends, Held_Open{i, end_idx, open_tag, end_lo}); err != nil { return hook.walk_result(nd.lo, hook.WALK_NO_MEMORY) }
					st.mute, st.mute_end = open_tag, true
				}
				continue
			}
		}
		if is_container {
			when .Levels in C {
				if st.keep == 0 && !ensure_levels(h, regs, st.open_depth, &st.held_levels, &st.rooms, false, nd.lo) {
					return hook.walk_result(nd.lo, hook.WALK_NO_MEMORY)
				}
			}
		}
		a, r, stop := held_send(&st, tok, on)
		if stop { return r }
		_ = a
		if is_container {
			if _, err := append(&open_ends, Held_Open{i, end_idx, open_tag, end_lo}); err != nil { return hook.walk_result(nd.lo, hook.WALK_NO_MEMORY) }
			st.open_depth += 1
			when .Skips in C {
				if st.keep == 0 {
					#partial switch a {
					case .Skip: st.mute = open_tag
					case .Rest: st.mute = max(u64)
					case .Keep, .Keep_Stubs:
						when .Keeps in C {
							K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
							Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
							IC :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0)
							st.keep, st.keep_stubs = open_tag, a == .Keep_Stubs
							when .Levels in IC {
								inner := (^Inner)(hook.keeps_inner(h))
								st.held_levels = hook.levels_held(inner)
								when .Rooms in IC { st.rooms = hook.rooms_end(inner) }
							}
							if _, kr, kstop := held_send(&st, tok, on); kstop { return kr }
						}
					}
				}
			}
		} else {
			when .Skips in C { if st.keep == 0 && tok.role == .Key && a == .Skip { st.skip_value = true } }
		}
	}
	for len(open_ends) > 0 {
		if r, stop := held_close_container(&st, pop(&open_ends), on); stop { return r }
	}
	return hook.walk_result(doc.nodes[root_val].lo, 0)
}
