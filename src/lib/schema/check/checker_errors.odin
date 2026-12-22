// Validation error path construction, first-failure arena, output memory budget, and sink entry recording.
package check

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

@(private)
destroy_first_arena :: proc(h: ^Checker) {
	if h.first_arena != nil {
		mem.dynamic_arena_destroy(h.first_arena)
		free(h.first_arena, h.allocator)
		h.first_arena = nil
	}
}

@(private = "file")
charge_output_budget :: proc(h: ^Checker, bytes: u64) -> bool {
	if h.mem_budget == nil || bytes == 0 { return true }
	if bytes > hook.memory_budget_left(h.mem_budget) {
		h.mem_budget.refused = true
		h.fatal = .Exceeded
		return false
	}
	h.mem_budget.held += bytes
	return true
}


@(private)
parent_record :: #force_inline proc "contextless" (pb: u64) -> ^Record {
	if pb == 0 || pb == u64(uintptr(&DEAD_RECORD)) { return nil }
	return (^Record)(uintptr(pb) - size_of(Record))
}

@(private)
resolve_err_owner :: #force_inline proc "contextless" (h: ^Checker, owner: ^Record, parent_b: u64, is_choice: bool) -> (err_owner: ^Record, alt_site: []tape.Step) #no_bounds_check {
	err_owner = owner
	if !is_choice {
		if orig := parent_record(parent_b); orig != nil && orig.meta != owner.meta {
			return orig, h.plan.uses[owner.meta].site
		}
	}
	return err_owner, nil
}

// Sets `.No_Memory` on `h` when the steps do not fit, and `emit_check_error_steps` records nothing after a fatal
// failure, so a short path is never reported.
@(private)
append_steps :: proc(h: ^Checker, out: ^[dynamic]tape.Step, steps: ..tape.Step) -> bool {
	if _, err := append(out, ..steps); err != nil {
		h.fatal = .No_Memory
		return false
	}
	return true
}

@(private = "file")
frame_instance_step :: #force_inline proc "contextless" (h: ^Checker, i: int, cur_owner: ^Record) -> (step: tape.Step, ok: bool) {
	fr := &h.frames[i]
	if .Is_Object in fr.flags {
		if .In_Seq in fr.flags {
			rec := cur_owner
			if i + 1 < h.sp {
				rec = parent_record(h.frames[i + 1].parent_b)
			}
			if rec == nil { return {}, false }
			nm := h.plan.meta[rec.meta].name
			is_member := len(nm) > 0
			if !is_member && fr.owner != nil {
				om := &h.plan.meta[fr.owner.meta]
				base := uintptr(raw_data(h.plan.records))
				end := base + uintptr(len(h.plan.records)) * size_of(Record)
				addr := uintptr(rec)
				if len(h.plan.records) > 0 && addr >= base && addr < end {
					rec_idx := i32((addr - base) / size_of(Record))
					is_member = om.members > 0 && rec_idx >= om.block && rec_idx < om.block + om.members
				}
			}
			if !is_member { return {}, false }
			return tape.Name(nm), true
		} else if .Has_Key in fr.flags {
			return tape.Name(fr.key_name), true
		}
		return {}, false
	}
	return tape.Index(int(fr.count) - 1 if fr.count > 0 else 0), true
}

@(private = "file")
walk_instance_path :: proc(h: ^Checker, out: ^[dynamic]tape.Step, cur_owner: ^Record) -> (depth: int, ok: bool) {
	if h.parent != nil {
		pd, pok := walk_instance_path(h.parent, out, h.parent_inst_owner if h.parent_inst_owner != nil else h.parent_owner)
		if !pok {
			if out != nil { h.fatal = .No_Memory }
			return 0, false
		}
		depth += pd + len(h.parent_extra)
		if out != nil && !append_steps(h, out, ..h.parent_extra) { return 0, false }
	}
	for i in 0 ..< h.sp {
		if step, sok := frame_instance_step(h, i, cur_owner); sok {
			depth += 1
			if out != nil && !append_steps(h, out, step) { return 0, false }
		}
	}
	return depth, true
}

@(private)
current_instance_depth :: proc(h: ^Checker, cur_owner: ^Record = nil) -> int {
	depth, _ := walk_instance_path(h, nil, cur_owner)
	return depth
}

@(private)
append_current_instance_path :: proc(h: ^Checker, out: ^[dynamic]tape.Step, cur_owner: ^Record = nil) -> bool {
	_, ok := walk_instance_path(h, out, cur_owner)
	return ok
}

@(private)
append_current_keyword_path :: proc(h: ^Checker, out: ^[dynamic]tape.Step, owner: ^Record, alt_site: []tape.Step = nil, replace_top := false) -> bool {
	if h.parent != nil && !append_current_keyword_path(h.parent, out, h.parent_owner) {
		h.fatal = .No_Memory
		return false
	}
	limit := h.sp - 1 if (replace_top && h.sp > 0) else h.sp
	for i in 0 ..< limit {
		fr := &h.frames[i]
		if fr.owner != nil {
			if .Is_Choice not_in fr.flags && .Is_Group_Array not_in fr.flags {
				if orig := parent_record(fr.parent_b); orig != nil && orig.meta != fr.owner.meta {
					if !append_steps(h, out, ..h.plan.uses[orig.meta].site) { return false }
				}
			}
			if !append_steps(h, out, ..h.plan.uses[fr.owner.meta].site) { return false }
		}
	}
	if owner != nil && !replace_top && (h.sp == 0 || h.frames[h.sp - 1].owner != owner) {
		if !append_steps(h, out, ..h.plan.uses[owner.meta].site) { return false }
	}
	return append_steps(h, out, ..alt_site)
}

// Unified error-entry emitter shared by both `Checker` and `Factor` error paths.
@(private)
emit_check_error_steps :: proc(
	h: ^Checker,
	target: ^Sink,
	kind: Error_Kind,
	at: u64,
	keyword, expected: string,
	inst_steps, kw_steps: []tape.Step,
	buffering: bool,
	replace_top := false,
) {
	if h.fatal != .None {
		if h.fatal == .No_Memory && target != nil { target.oom = true }
		return
	}
	if target == nil && h.first_recorded { return }
	if target != nil && !buffering && target.max_errors > 0 && len(target.entries) >= target.max_errors { return }
	if !(buffering && target != nil) && h.mem_budget != nil {
		est := u64(size_of(Check_Error)) + u64(len(expected) + len(keyword)) + u64(len(inst_steps) + len(kw_steps)) * u64(size_of(tape.Step))
		for s in inst_steps {
			if v, ok := s.(tape.Name); ok { est += u64(len(string(v))) + spell.token_escaped_len(string(v)) }
		}
		for s in kw_steps {
			if v, ok := s.(tape.Name); ok { est += u64(len(string(v))) + spell.token_escaped_len(string(v)) }
		}
		if !charge_output_budget(h, est) {
			if target != nil { target.oom = true }
			return
		}
	}
	arena: runtime.Allocator
	if target == nil {
		a, aok := checker_first_arena_ensure(h)
		if !aok { return }
		arena = a
	} else {
		arena = sink_ensure(target, h.scratch if buffering else h.allocator)
	}
	inst_ptr, ierr := tape.pointer_of(inst_steps, arena)
	kw_ptr, kerr := tape.pointer_of(kw_steps, arena)
	path_cp, perr := tape.clone_steps(inst_steps, arena)
	kw_cp, kperr := tape.clone_steps(kw_steps, arena)
	exp_cp, kw_str: string
	eerr, kserr: runtime.Allocator_Error
	if len(expected) > 0 { exp_cp, eerr = strings.clone(expected, arena) }
	if len(keyword) > 0 { kw_str, kserr = strings.clone(keyword, arena) }
	if ierr != nil || kerr != nil || perr != nil || kperr != nil || eerr != nil || kserr != nil {
		if target != nil { target.oom = true }
		h.fatal = .No_Memory
		return
	}
	entry := Check_Error{
		kind = kind, at = at + h.at_bias,
		instance_location = inst_ptr, keyword_location = kw_ptr,
		keyword = kw_str, expected = exp_cp, path = path_cp, keyword_path = kw_cp,
	}
	if target == nil {
		h.first_err, h.first_recorded = entry, true
		return
	}
	if _, err := append(&target.entries, entry); err != nil {
		target.oom = true
		h.fatal = .No_Memory
		return
	}
	if buffering {
		cfo_h := h
		for cfo_h != nil && cfo_h.choice_sink_fo < 0 {
			cfo_h = cfo_h.parent
		}
		if cfo_h != nil && int(cfo_h.choice_sink_fo) < cfo_h.nf {
			cfo := factored_at(cfo_h, int(cfo_h.choice_sink_fo))
			if target == cfo.choice_sink {
				no_mem := replace_top && ((cfo_h == h && h.sp == int(cfo.parent_sp) + 2) || (cfo_h != h && h.parent == cfo_h && h.sp == 1 && h.parent_owner != nil))
				pad := len(cfo.choice_sink.entries) - 1
				if pad > len(cfo.choice_no_member) && resize(&cfo.choice_no_member, pad) != nil {
					target.oom = true
					h.fatal = .No_Memory
					return
				}
				if _, err := append(&cfo.choice_no_member, no_mem); err != nil {
					target.oom = true
					h.fatal = .No_Memory
					return
				}
			}
		}
	}
}

@(private = "file")
record_error_to :: proc(h: ^Checker, target: ^Sink, kind: Error_Kind, at: u64, keyword, expected: string, owner: ^Record, extra_kw := "", alt_site: []tape.Step = nil, replace_top := false, extra_inst: []tape.Step = nil) {
	inst_steps := make([dynamic]tape.Step, h.scratch)
	kw_steps := make([dynamic]tape.Step, h.scratch)
	defer {
		delete(inst_steps)
		delete(kw_steps)
	}
	ok := append_current_instance_path(h, &inst_steps, owner) &&
		(len(extra_inst) == 0 || append_steps(h, &inst_steps, ..extra_inst)) &&
		append_current_keyword_path(h, &kw_steps, owner, alt_site, replace_top)
	ok = ok && (len(extra_kw) == 0 || append_steps(h, &kw_steps, tape.Name(extra_kw)))
	ok = ok && (len(keyword) == 0 || (kind == .Not_Allowed && keyword == "false") || append_steps(h, &kw_steps, tape.Name(keyword)))
	if !ok {
		if target != nil { target.oom = true }
		return
	}
	emit_check_error_steps(h, target, kind, at, keyword, expected, inst_steps[:], kw_steps[:], h.buffering_choice, replace_top)
}

@(private)
emit_or_first :: proc(h: ^Checker, kind: Error_Kind, at: u64, keyword, expected: string, owner: ^Record, extra_kw := "", alt_site: []tape.Step = nil, replace_top := false, extra_inst: []tape.Step = nil) {
	if h.sink != nil && !h.quiet {
		record_error_to(h, h.sink, kind, at, keyword, expected, owner, extra_kw, alt_site, replace_top, extra_inst)
	} else {
		record_first_failure(h, kind, at, keyword, expected, owner, extra_kw, alt_site, replace_top, extra_inst)
	}
}

@(private = "file")
checker_first_arena_ensure :: proc(h: ^Checker, charge_budget := true) -> (runtime.Allocator, bool) {
	if h.first_arena == nil {
		if charge_budget && !charge_output_budget(h, u64(size_of(mem.Dynamic_Arena))) {
			return {}, false
		}
		a, err := new(mem.Dynamic_Arena, h.allocator)
		if err != nil {
			h.fatal = .No_Memory
			return {}, false
		}
		mem.dynamic_arena_init(a, h.allocator, h.allocator, block_size = 512)
		h.first_arena = a
	}
	return mem.dynamic_arena_allocator(h.first_arena), true
}

@(private)
record_first_failure :: proc(h: ^Checker, kind: Error_Kind, at: u64, keyword, expected: string, owner: ^Record, extra_kw := "", alt_site: []tape.Step = nil, replace_top := false, extra_inst: []tape.Step = nil) {
	if h.first_recorded || h.quiet { return }
	record_error_to(h, nil, kind, at, keyword, expected, owner, extra_kw, alt_site, replace_top, extra_inst)
}

@(private)
copy_first_error :: proc(dst, src: ^Checker) {
	if dst.first_recorded || !src.first_recorded { return }
	dst.first_err, dst.first_arena, dst.first_recorded = src.first_err, src.first_arena, true
	src.first_arena = nil
}
