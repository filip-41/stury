package dotenv

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Framed record streams over a dotenv text.
// - `.Concatenated`: the whole non-empty text as one record (zero records for empty input).
// - `.Members`: each `KEY=VALUE` member of the root object streamed directly in a single zero-allocation pass.

Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	scan_pos:      int,
	steps:         u64,
	cur_val:       tape.Token,
	cur_end:       u64,
	cur_tolerated: bool,
}

// Opens a framed record stream over `src`. Accepts `.Concatenated` and `.Members`; refuses `.Lines`, `.Seq`, `.Elements`, and `pieces`.
records_open :: proc(src: []u8, framing := tape.Framing.Concatenated, spec := Spec.Dotenv, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec = spec
	r.allocator = context.allocator
	allowed := build.Framings{.Concatenated, .Members}
	_ = build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, allowed, {})
	return
}

// Validates the next batch of records of `r`, filling `out` with any faulting records.
@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if walk_lax(r.opts) {
		return records_validate_as(r, out, true, allocator)
	}
	return records_validate_as(r, out, false, allocator)
}

// Evaluates `path` over each record in the next batch of `r`.
@(require_results)
records_find :: proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	if walk_lax(r.opts) {
		return records_find_as(r, path, out, answers, true, read, allocator)
	}
	return records_find_as(r, path, out, answers, false, read, allocator)
}

// Scans `demand` over each record in the next batch of `r`.
@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	if walk_lax(r.opts) {
		return records_scan_as(r, demand, out, docs, true, read, allocator)
	}
	return records_scan_as(r, demand, out, docs, false, read, allocator)
}

@(private = "file")
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) {
		return record_frame(container_of(r, Records, "records"), a)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), LAX, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate(r, out, &FORMATS[.Dotenv], &RULES, caller, frame, walk)
}

@(private = "file")
records_find_as :: #force_no_inline proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) {
		return record_frame(container_of(r, Records, "records"), a)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), LAX, h, regs, a, ctx, build.finder_key_skip_hook)
	}
	return build.records_find(r, path, out, answers, &FORMATS[.Dotenv], &RULES, read, caller, nil, nil, frame, walk)
}

@(private = "file")
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	frame :: #force_inline proc(r: ^tape.Records, a: runtime.Allocator) -> (u64, u64, bool) {
		return record_frame(container_of(r, Records, "records"), a)
	}
	walk :: #force_inline proc(r: ^tape.Records, lo, cut: u64, alone: bool, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(container_of(r, Records, "records"), LAX, h, regs, a, ctx, build.scanner_key_skip_hook)
	}
	n := build.records_scan(r, demand, out, docs, &FORMATS[.Dotenv], &RULES, read, caller, nil, node_bound, frame, walk)
	for &doc in docs[:n] {
		doc, _ = spelled_present(doc, nil)
	}
	return n
}

@(private = "file")
record_frame :: proc(r: ^Records, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) #no_bounds_check {
	n := u64(len(r.src))
	if r.at == .Done {
		return
	}
	if r.framing == .Concatenated {
		if r.pos >= n {
			r.at = .Done
			return
		}
		bom := u64(spell.bom_length(r.src))
		start := bom if r.pos == 0 else r.pos
		return start, n, true
	}

	// `.Members`: if `path` is non-empty, dotenv has only scalar members so a found path is never an object.
	if len(r.path) > 0 {
		ans, err := find(r.src, r.path, r.spec, {}, r.opts, allocator)
		if err != nil {
			r.err = err
		} else if ans.outcome == .Found {
			r.err = tape.Bad_Option{"framing"}
		}
		r.at = .Done
		return
	}

	if r.at == .Start {
		when size_of(int) > size_of(u32) {
			if len(r.src) > int(max(u32)) {
				r.err, r.at = runtime.Allocator_Error.Out_Of_Memory, .Done
				return
			}
		}
		r.at = .Open
		r.scan_pos = spell.bom_length(r.src)
		r.steps = tape.read_steps(r.opts)
		r.steps -= 1
		if r.steps == 0 {
			r.err, r.at = tape.Exceeded{at = u64(r.scan_pos), kind = .Steps}, .Done
			return
		}
	}

	allow_invalid_utf8 := .Invalid_Utf8 in r.opts.tolerate
	src := r.src
	slen := len(src)
	pos := r.scan_pos
	for pos < slen {
		pos = config.skip_hws(src, pos, slen)
		if pos >= slen {
			break
		}
		b := src[pos]
		if b == '\n' || b == '\r' {
			pos = config.step_eol(src, pos)
			continue
		}
		if b == '#' {
			ce, _, cv := scan_comment(src, pos, allow_invalid_utf8)
			if cv != 0 {
				_, r.err, _ = hook.walk_error(cv, &RULES)
				r.at = .Done
				return
			}
			pos = config.step_eol(src, ce)
			continue
		}

		r.steps -= 1
		if r.steps == 0 {
			r.err, r.at = tape.Exceeded{at = u64(pos), kind = .Steps}, .Done
			return
		}

		key_tok, eq_after, kv := scan_key_and_eq(src, pos)
		if kv != 0 {
			_, r.err, _ = hook.walk_error(kv, &RULES)
			r.at = .Done
			return
		}
		sv, vv := scan_value(src, eq_after, allow_invalid_utf8)
		if vv != 0 {
			_, r.err, _ = hook.walk_error(vv, &RULES)
			r.at = .Done
			return
		}

		r.key = key_tok
		r.cur_val = sv.tok
		r.cur_end = u64(sv.end_pos)
		r.cur_tolerated = sv.tolerated
		r.scan_pos = sv.next_pos

		head, _ := bounds(src, sv.tok)
		return sv.tok.lo - u64(head), r.cur_end, true
	}

	r.scan_pos = pos
	r.at = .Done
	return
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
		return member_walk(r, h, regs, on)
	}
	_, err, tol := walk_text(r.src, LAX, r.opts, h, regs, allocator, ctx, on)
	if err == nil {
		walked.res = hook.walk_result(u64(len(r.src)), 0)
	} else if fault, is_fault := err.(tape.Fault); is_fault {
		r.err, r.at = fault, .Done
		return
	} else {
		none: hook.No_Hooks
		none_regs: hook.Regs
		if _, e, _ := walk_text(r.src, LAX, r.opts, &none, &none_regs, allocator, ctx, hook.no_hook); e != nil {
			r.err, r.at = e, .Done
			return
		}
		walked.res = record_refusal(err)
	}
	walked.hi = u64(len(r.src))
	walked.tolerated = tol
	walked.ok = true
	r.pos, r.at = walked.hi, .After
	return
}

@(private = "file")
member_walk :: proc(
	r: ^Records,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (walked: build.Record_Walk) {
	P :: intrinsics.type_field_type(H, hook.PROTOCOL_FIELD)
	C :: intrinsics.type_polymorphic_record_parameter_value(P, 0)
	s := regs^
	defer regs^ = s

	when .Rooms in C {
		if uintptr(s.a) >= hook.rooms_end(h) {
			if !hook.rooms_grow(h, &s, r.cur_val.lo) {
				walked.res = hook.walk_result(r.cur_val.lo, hook.WALK_NO_MEMORY)
				walked.hi = u64(len(r.src))
				walked.ok = true
				r.pos, r.at = walked.hi, .After
				return
			}
		}
	}
	a: hook.Action
	s, a = on(h, s, r.cur_val)
	if a == .Grow {
		when .Rooms in C {
			if !hook.rooms_grow(h, &s, r.cur_val.lo) {
				walked.res = hook.walk_result(r.cur_val.lo, hook.WALK_NO_MEMORY)
				walked.hi = u64(len(r.src))
				walked.ok = true
				r.pos, r.at = walked.hi, .After
				return
			}
			s, a = on(h, s, r.cur_val)
		}
	}
	if a == .Stop {
		walked.res = hook.walk_result(r.cur_end, hook.WALK_STOPPED)
	} else {
		walked.res = hook.walk_result(r.cur_end, 0)
	}
	walked.hi = r.cur_end
	walked.tolerated = r.cur_tolerated
	walked.ok = true
	r.pos, r.at = walked.hi, .After
	return
}

@(private = "file")
record_refusal :: proc "contextless" (err: tape.Error) -> hook.Walk_Result {
	#partial switch e in err {
	case tape.Exceeded:
		#partial switch e.kind {
		case .Depth:
			return hook.walk_result(e.at, hook.WALK_TOO_DEEP)
		case .Steps:
			return hook.walk_result(e.at, hook.WALK_STEPS)
		case .Nodes:
			return hook.walk_result(e.at, hook.WALK_NODES)
		}
	}
	return hook.walk_result(0, hook.WALK_NO_MEMORY)
}
