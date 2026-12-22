package dotenv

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
	allowed := build.Framings{.Concatenated, .Members}
	_ = build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, allowed, {})
	return
}

// Validates the next batch of records of `r`, filling `out` with any faulting records.
@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if r.framing == .Concatenated && walk_lax(r.opts) {
		return records_validate_as(r, out, true, allocator)
	}
	return records_validate_as(r, out, false, allocator)
}

// Reads the next batch of records from `r` into `out` without building documents.
@(require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if r.framing == .Concatenated && walk_lax(r.opts) {
		return records_next_as(r, out, true, allocator)
	}
	return records_next_as(r, out, false, allocator)
}

// Scans `demand` over each record in the next batch of `r`.
@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	if r.framing == .Concatenated && walk_lax(r.opts) {
		return records_scan_as(r, demand, out, docs, true, read, allocator)
	}
	return records_scan_as(r, demand, out, docs, false, read, allocator)
}

@(private = "file")
records_validate_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_validate_tree(r, out, &FORMATS[.Dotenv], &RULES, caller, record_frame, walk)
}

@(private = "file")
records_next_as :: #force_no_inline proc(r: ^Records, out: []tape.Record, $LAX: bool, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, LAX, h, regs, a, ctx, hook.no_hook)
	}
	return build.records_next_tree(r, out, &FORMATS[.Dotenv], &RULES, caller, record_frame, walk)
}

@(private = "file")
records_scan_as :: #force_no_inline proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, $LAX: bool, read: tape.Read_Options, caller: runtime.Allocator) -> int {
	walk :: #force_inline proc(r: ^Records, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> build.Record_Walk {
		return record_walk(r, LAX, h, regs, a, ctx, build.scanner_key_skip_hook)
	}
	return build.records_scan_tree(r, demand, out, docs, &FORMATS[.Dotenv], &RULES, read, caller, false, node_bound, record_frame, walk, build.spelled_present)
}

@(private = "file")
record_frame :: proc(r: ^Records, allocator: runtime.Allocator) -> (lo, cut: u64, ok: bool) #no_bounds_check {
	if r.framing == .Concatenated {
		return build.record_frame_concat(&r.records)
	}
	if r.at == .Done {
		return
	}

	// `.Members`: if `path` is non-empty, dotenv has only scalar members so a found path is never an object.
	if len(r.path) > 0 {
		probe_walk :: proc "contextless" (src: []u8, opts: tape.Options, h: ^config.Flat_Path_Probe, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_text(src, true, opts, h, regs, a, ctx, config.flat_path_probe_key)
		}
		config.flat_members_path_check(&r.records, &FORMATS[.Dotenv], nil, allocator, probe_walk)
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
	for {
		b: u8
		eof: bool
		pos, b, eof = scan_next_entry_start(src, pos, slen)
		if eof {
			break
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
		r.cur_tolerated = (sv.tok.spelling & tape.SPELLING_LAX) != 0
		r.scan_pos = sv.next_pos

		head, _ := tape.bounds_quoted(src, sv.tok)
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
		return config.flat_member_walk(&r.records, r.cur_val, r.cur_end, r.cur_tolerated, h, regs, on)
	}
	walk_one :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^H, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, LAX, rec.opts, hh, rg, a, c, on)
	}
	walk_none :: #force_inline proc "contextless" (rec: ^tape.Records, hh: ^hook.No_Hooks, rg: ^hook.Regs, a: runtime.Allocator, c: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(rec.src, LAX, rec.opts, hh, rg, a, c, hook.no_hook)
	}
	return build.record_walk_concat(&r.records, h, regs, allocator, ctx, walk_one, walk_none)
}
