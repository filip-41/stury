package msgpack

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Wire-format rules a MessagePack item is read by:
// - `.Msgpack`: standard MessagePack (rejecting never-used `0xc1`, invalid UTF-8 unless `.Invalid_Utf8` tolerated,
//   malformed Timestamp `ext -1`, truncated payloads, trailing bytes, and non-scalar keys).
// - `.Compact`: canonical shortest encoding (shortest integer, binary, string, array, map, ext head,
//   binary64->binary32 narrowing when lossless, and shortest 32/64/96-bit Timestamp encoding).
Spec :: enum u8 {
	Msgpack,
	Compact,
}

Options :: tape.Options

CAPS :: tape.Caps{.Rewalk, .Walks_Alone, .Binary}

// MessagePack's detail of a fault's kind, in `tape.Fault.detail`.
@(private)
Detail :: enum u8 {
	None,
	Reserved_Type,   // `Bad_Char`: never-used format byte 0xc1
	Invalid_Utf8,    // `Bad_Char`: a string that is not valid UTF-8
	Bad_Key,         // `Bad_Char`: a map key that is not an integer, text string, or byte string
	Bad_Timestamp,   // `Bad_Char`: a timestamp ext (-1) with invalid payload length or nanoseconds >= 10^9
	Count_Too_Large, // `Truncated`: a container count that the remaining bytes cannot hold, at its head
	Trailing,        // `Bad_Char`: trailing bytes after the item
	No_Item,         // `Truncated`: empty input with no item
	Not_Preferred,   // `Bad_Char`: an item not in compact (shortest) representation
}

// MessagePack's `tape.Rules`, one rule per `Detail` in its order.
@(private, rodata)
RULES := tape.Rules{"msgpack", {
	{},
	{"reserved_type", "Never-used MessagePack format byte 0xc1"},
	{"invalid_utf8", "String is not valid UTF-8"},
	{"bad_key", "Map key is not an integer, string, or binary"},
	{"bad_timestamp", "Invalid MessagePack timestamp payload"},
	{"count_too_large", "Container count larger than remaining bytes"},
	{"trailing", "Trailing bytes after the item"},
	{"no_item", "No data item"},
	{"not_preferred", "Item is not in compact encoding"},
}}

@(private, rodata)
FORMATS := [Spec]tape.Format {
	.Msgpack = {
		name      = "msgpack",
		id        = ID,
		facts     = {.Tag, .Tag_Number},
		caps      = CAPS,
		dups      = .Last,
		bounds    = bounds,
		decode    = text_decoded,
		number    = number_value,
		same_text = same_text,
		key_hash  = key_hash,
		room      = decode_room,
		close_end = close_end,
	},
	.Compact = {
		name      = "msgpack-compact",
		id        = ID + 1,
		facts     = {.Tag, .Tag_Number},
		caps      = CAPS,
		dups      = .Last,
		bounds    = bounds,
		decode    = text_decoded,
		number    = number_value,
		same_text = same_text,
		key_hash  = key_hash,
		room      = decode_room,
		close_end = close_end,
	},
}

// Marks `doc` with `.Dates` (for `tape.date_kind`) and adds `.Tag` to `doc.present` if any surviving
// `.Tag_Number` fact is a MessagePack Timestamp (`ext -1`).
@(private)
mark_dates :: proc "contextless" (doc: ^tape.Document) {
	doc.flags += {.Dates}
	if .Tag_Number in doc.present {
		for f in doc.facts {
			if f.kind == .Tag_Number && f.value_at == max(u32) && .Negative in f.marks {
				doc.present += {.Tag}
				break
			}
		}
	}
}

// Central base Format_Id for MessagePack specs (18..19: Msgpack, Compact).
@(private)
ID :: tape.FORMAT_ID_MSGPACK

// Returns the `tape.Format` handle of `spec`, or nil when out of range.
as :: proc "contextless" (spec: Spec) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// Returns the `tape.Reads` dispatch table for `spec`, or nil when out of range.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, find, scan, Records, records_open, records_validate, records_find, records_scan) if spec <= max(Spec) else nil
}

// Returns `(head, tail)` authored bytes around scalar token `t`'s payload.
// Never reads `src` (`hold.odin` calls `bounds(nil, t)`). General `ext` (`STR_EXT` has bits 11..13 = 0) and
// Timestamp (`is_timestamp`) return `(0, 0)` because their `ext` head is already held as a `.Tag_Number` fact.
@(private = "file")
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	_ = src
	if (t.kind != .String && t.kind != .Bytes) || is_timestamp(t) {
		return 0, 0
	}
	return head_of_spelling(t.spelling), 0
}

// Returns the byte offset just past container node `at` of `doc`, or false when `at` is non-root in a `.Held` document.
@(private = "file")
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	if .Held in doc.flags {
		return 0, false
	}
	last := at + tape.Node_Index(doc.nodes[at].n) - 1
	t := doc.nodes[last]
	if t.kind > .Plain {
		return t.lo + u64(container_head_len(doc.src[t.lo])), true
	}
	return t.lo + u64(t.n), true
}

// Validates that `src` is a single well-formed MessagePack item under `spec`.
@(require_results)
validate :: #force_inline proc(src: []u8, spec := Spec.Msgpack, opts := Options{}, allocator := context.allocator) -> tape.Error {
	hook.probe_stack(READ_STACK)
	if spec <= max(Spec) && opts.runner != nil && opts.runner.threads > 0 && opts.pieces == nil && opts.budget.steps == 0 && len(src) >= tape.PARALLEL_FROM && tape.options_refused(&FORMATS[spec], opts) == nil && tape.validate_dups(&FORMATS[spec], opts) {
		switch spec {
		case .Msgpack:
			return validate_parallel(src, .Msgpack, opts, allocator)
		case .Compact:
			return validate_parallel(src, .Compact, opts, allocator)
		}
	}
	lax := tape.read_lax(opts)
	switch spec {
	case .Msgpack:
		return validate_as(src, .Msgpack, true, opts, allocator) if lax else validate_as(src, .Msgpack, false, opts, allocator)
	case .Compact:
		return validate_as(src, .Compact, true, opts, allocator) if lax else validate_as(src, .Compact, false, opts, allocator)
	}
	return tape.Bad_Option{"spec"}
}

// Builds a `tape.Document` from the MessagePack item in `src`.
@(require_results)
build :: #force_inline proc(src: []u8, spec := Spec.Msgpack, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	hook.probe_stack(READ_STACK)
	if spec <= max(Spec) && opts.runner != nil && opts.runner.threads > 0 && opts.pieces == nil && len(src) >= tape.PARALLEL_FROM && tape.options_refused(&FORMATS[spec], opts) == nil {
		switch spec {
		case .Msgpack:
			return build_parallel(src, .Msgpack, opts, allocator)
		case .Compact:
			return build_parallel(src, .Compact, opts, allocator)
		}
	}
	lax := tape.read_lax(opts)
	switch spec {
	case .Msgpack:
		if lax { return build_as(src, .Msgpack, true, opts, allocator) }
		return build_as(src, .Msgpack, false, opts, allocator)
	case .Compact:
		if lax { return build_as(src, .Compact, true, opts, allocator) }
		return build_as(src, .Compact, false, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

// Finds the first value reached by `path` in `src` without materializing a full document.
@(require_results)
find :: #force_inline proc(src: []u8, path: []tape.Step, spec := Spec.Msgpack, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Span_Answer, tape.Error) {
	hook.probe_stack(READ_STACK)
	lax := tape.read_lax(opts)
	switch spec {
	case .Msgpack:
		if lax { return find_as(src, path, .Msgpack, true, read, opts, allocator) }
		return find_as(src, path, .Msgpack, false, read, opts, allocator)
	case .Compact:
		if lax { return find_as(src, path, .Compact, true, read, opts, allocator) }
		return find_as(src, path, .Compact, false, read, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

// Scans `src` according to `demand` into a partial document containing only demanded paths and their facts.
@(require_results)
scan :: #force_inline proc(src: []u8, demand: ^tape.Demand, spec := Spec.Msgpack, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	hook.probe_stack(READ_STACK)
	lax := tape.read_lax(opts)
	switch spec {
	case .Msgpack:
		if lax { return scan_as(src, demand, .Msgpack, true, read, opts, allocator) }
		return scan_as(src, demand, .Msgpack, false, read, opts, allocator)
	case .Compact:
		if lax { return scan_as(src, demand, .Compact, true, read, opts, allocator) }
		return scan_as(src, demand, .Compact, false, read, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

// Walks `src` as `S` for hook `h` from initial registers `regs`.
walk :: proc(src: []u8, $S: Spec, opts: Options, h: ^$H, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), allocator := context.allocator) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	hook.probe_stack(READ_STACK)
	#assert(.Walk not_in intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0))
	if e := tape.options_refused(&FORMATS[S], opts); e != nil {
		return 0, e, false
	}
	ctx := context
	if opts.pieces != nil {
		return piece_read(src, S, opts, h, regs, allocator, &ctx, on)
	}
	if opts.budget.steps != 0 {
		return walk_text(src, S, true, opts, h, regs, allocator, &ctx, on)
	}
	return walk_text(src, S, false, opts, h, regs, allocator, &ctx, on)
}

@(private)
validate_as :: #force_no_inline proc(src: []u8, $S: Spec, $LAX: bool, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	when LAX {
		if opts.pieces != nil {
			return validate_pieces(src, S, opts, allocator)
		}
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, hook.no_hook)
	}
	return ops_build.read_validate(src, &FORMATS[S], opts, allocator, WALK_LEVELS, walk_fn)
}

@(private)
build_as :: #force_no_inline proc(src: []u8, $S: Spec, $LAX: bool, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	when LAX {
		if opts.pieces != nil {
			doc, err := build_pieces(src, S, opts, caller)
			if err == nil && doc.format != nil {
				mark_dates(&doc)
			}
			return doc, err
		}
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, ops_build.builder_hook_facts)
	}
	doc, err := ops_build.read_build(src, &FORMATS[S], &RULES, opts, caller, node_bound, walk_fn, ops_build.builder_finish_dups)
	if err == nil && doc.format != nil {
		mark_dates(&doc)
	}
	return doc, err
}

@(private)
scan_as :: #force_no_inline proc(src: []u8, demand: ^tape.Demand, $S: Spec, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	when LAX {
		if opts.pieces != nil && tape.path_dups(&FORMATS[S], opts) {
			doc, err := scan_pieces(src, demand, S, read, opts, caller)
			if err == nil && doc.format != nil {
				mark_dates(&doc)
			}
			return doc, err
		}
	}
	rewalk :: proc "contextless" (h: ^ops_build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result {
		return walk_again((^Walk(S, ops_build.Scanner, LAX, ops_build.SCANNER_CAPS))(h.walk), h.b.doc.src, lo, regs, ops_build.scanner_hook)
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, ops_build.scanner_hook)
	}
	doc, err := ops_build.read_scan(src, demand, &FORMATS[S], read, opts, caller, rewalk, node_bound, walk_fn)
	if err == nil && doc.format != nil {
		mark_dates(&doc)
	}
	return doc, err
}

@(private)
find_as :: #force_no_inline proc(src: []u8, path: []tape.Step, $S: Spec, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Span_Answer, tape.Error) {
	when LAX {
		if opts.pieces != nil && tape.path_dups(&FORMATS[S], opts) {
			return find_pieces(src, path, S, read, opts, caller)
		}
	}
	rewalk :: proc "contextless" (h: ^ops_build.Finder, lo: u64) -> hook.Walk_Result {
		return finder_rewalk(h, lo, S, LAX)
	}
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, ops_build.finder_hook)
	}
	return ops_build.read_find(src, path, &FORMATS[S], read, opts, caller, respell, rewalk, walk_fn)
}

@(private)
finder_rewalk :: #force_inline proc "contextless" (h: ^ops_build.Finder, lo: u64, $S: Spec, $LAX: bool) -> hook.Walk_Result {
	w := (^Walk(S, ops_build.Finder, LAX, ops_build.FINDER_CAPS))(h.walk)
	at := lo
	if intrinsics.expect(w.has_ext, false) {
		at = finder_resolve_ext_lo(h, lo)
	}
	regs: hook.Regs
	return walk_again(w, h.src, at, &regs, ops_build.finder_hook)
}

// Resolves the true MessagePack item start offset when `Finder` replays an element of an array that may contain
// `ext`/Timestamp items (whose `Span_Answer.lo` points to their payload rather than their `ext` head).
@(private = "file", cold)
finder_resolve_ext_lo :: #force_no_inline proc "contextless" (h: ^ops_build.Finder, lo: u64) -> u64 #no_bounds_check {
	if h.entered <= 0 {
		return lo
	}
	src := h.src
	arr_lo := h.opens[h.entered - 1]
	if arr_lo >= u64(len(src)) {
		return lo
	}
	b := src[arr_lo]
	total, hl: u64
	if b >= 0x90 && b <= 0x9f {
		total, hl = u64(b & 0x0f), 1
	} else if b == 0xdc || b == 0xdd {
		wlen := arg_width(b)
		ok: bool
		total, ok = read_arg(src, arr_lo, wlen)
		if !ok {
			return lo
		}
		hl = u64(1 + wlen)
	} else {
		return lo
	}
	step := h.steps[h.entered - 1]
	#partial switch s in step {
	case tape.Index:
		if s >= 0 {
			return lo
		}
		from_end := u64(0) - u64(i64(s))
		if from_end > total {
			return lo
		}
		target := total - from_end
		pos := arr_lo + hl
		for e := u64(0); e < target; e += 1 {
			next, ok := skip_mp_item(src, pos, u64(len(src)))
			if !ok {
				return lo
			}
			pos = next
		}
		return pos
	case tape.Slice:
		nt := i64(total)
		from := max(i64(s.lo) + nt if s.lo < 0 else i64(s.lo), 0)
		to := nt
		if hi, bounded := s.hi.?; bounded {
			to = i64(hi) + nt if hi < 0 else min(i64(hi), nt)
		}
		if s.limit > 0 && to - from > i64(s.limit) {
			to = from + i64(s.limit)
		}
		pos := arr_lo + hl
		for e := u64(0); e < total; e += 1 {
			next, ok := skip_mp_item(src, pos, u64(len(src)))
			if !ok {
				return lo
			}
			if i64(e) >= from && i64(e) < to {
				if pos == lo || (pos < lo && lo < next) {
					return pos
				}
				if pos < lo && lo == next && src[pos] >= 0xc7 && src[pos] <= 0xc9 {
					return pos
				}
			}
			pos = next
		}
	}
	return lo
}
