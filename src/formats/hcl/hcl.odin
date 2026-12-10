package hcl

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// HCL2 (HashiCorp Configuration Language) codec.
// Root is always an `.Object`; blocks with 0 labels map to single objects (or `.Array` when repeated),
// and labeled blocks nest into merged label maps per the canonical HCL2 JSON specification.

Spec :: enum u8 {
	Hcl,
}

Options :: tape.Options

ID :: tape.FORMAT_ID_HCL
CAPS :: tape.Caps{.Names_Ahead, .Json_Numbers}
FACTS :: tape.COMMENTS + {.Style}

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.Hcl = {
		name      = "hcl",
		id        = ID,
		facts     = FACTS,
		caps      = CAPS,
		dups      = .Refuse,
		refuses   = {.Invalid_Utf8},
		bounds    = bounds,
		decode    = text_decoded,
		number    = tape.number_strict,
		same_text = same_text,
		key_hash  = key_hash,
		room      = decode_room,
		close_end = close_end,
	},
}

// Returns the static `tape.Format` handle for `spec`, or nil if out of range.
as :: proc "contextless" (spec := Spec.Hcl) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// Returns the dynamic `tape.Reads` dispatch table for `spec`, or nil if out of range.
reads :: proc "contextless" (spec := Spec.Hcl) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, find, scan, Records, records_open, records_validate, records_find, records_scan) if spec <= max(Spec) else nil
}

// Validates `src` as HCL2, returning nil on success or the first syntax/budget error.
@(require_results)
validate :: #force_inline proc(src: []u8, spec := Spec.Hcl, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	lax := opts.budget.steps != 0
	switch spec {
	case .Hcl:
		return validate_as(src, .Hcl, true, opts, allocator) if lax else validate_as(src, .Hcl, false, opts, allocator)
	}
	return tape.Bad_Option{"spec"}
}

// Builds a queryable `tape.Document` for HCL2 input `src` with comments preserved as facts.
@(require_results)
build :: #force_inline proc(src: []u8, spec := Spec.Hcl, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	lax := opts.budget.steps != 0
	switch spec {
	case .Hcl:
		if lax {
			return build_as(src, .Hcl, true, opts, allocator)
		}
		return build_as(src, .Hcl, false, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

// Finds the first value reached by `path` in HCL2 input `src` without building a full document.
@(require_results)
find :: #force_inline proc(src: []u8, path: []tape.Step, spec := Spec.Hcl, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Span_Answer, tape.Error) {
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	lax := opts.budget.steps != 0
	switch spec {
	case .Hcl:
		if lax {
			return find_as(src, path, .Hcl, true, read, opts, allocator)
		}
		return find_as(src, path, .Hcl, false, read, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

// Scans HCL2 input `src`, retaining only nodes reached by `demand`.
@(require_results)
scan :: #force_inline proc(src: []u8, demand: ^tape.Demand, spec := Spec.Hcl, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	lax := opts.budget.steps != 0
	switch spec {
	case .Hcl:
		if lax {
			return scan_as(src, demand, .Hcl, true, read, opts, allocator)
		}
		return scan_as(src, demand, .Hcl, false, read, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

// Walks HCL2 input `src` directly into hook `h` from registers `regs`.
walk :: proc(
	src: []u8,
	$S: Spec,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	allocator := context.allocator,
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	#assert(.Walk not_in intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0))
	if opts.pieces != nil {
		return 0, tape.Bad_Option{"pieces"}, false
	}
	if e := tape.options_refused(&FORMATS[S], opts); e != nil {
		return 0, e, false
	}
	ctx := context
	if opts.budget.steps != 0 {
		return walk_text(src, S, true, opts, h, regs, allocator, &ctx, on)
	}
	return walk_text(src, S, false, opts, h, regs, allocator, &ctx, on)
}

@(private = "file")
validate_as :: #force_no_inline proc(src: []u8, $S: Spec, $LAX: bool, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, hook.no_hook)
	}
	return ops_build.read_validate(src, &FORMATS[S], opts, allocator, -1, walk_fn)
}

@(private = "file")
build_as :: #force_no_inline proc(src: []u8, $S: Spec, $LAX: bool, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, ops_build.builder_hook_facts)
	}
	// Duplicate keys are rejected during `Hcl_Tree` construction, so no post-build duplicate scan is needed.
	return ops_build.read_build(src, &FORMATS[S], &RULES, opts, caller, node_bound, walk_fn, builder_finish_noop, max(int))
}

@(private)
builder_finish_noop :: proc(doc: ^tape.Document, opts: tape.Options, rules: ^tape.Rules) -> tape.Error {
	_, _, _ = doc, opts, rules
	return nil
}

@(private = "file")
scan_as :: #force_no_inline proc(src: []u8, demand: ^tape.Demand, $S: Spec, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, ops_build.scanner_key_skip_hook)
	}
	return spelled_present(ops_build.read_scan(src, demand, &FORMATS[S], read, opts, caller, nil, node_bound, walk_fn))
}

@(private = "file")
find_as :: #force_no_inline proc(src: []u8, path: []tape.Step, $S: Spec, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Span_Answer, tape.Error) {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, ops_build.finder_key_skip_hook)
	}
	return ops_build.read_find(src, path, &FORMATS[S], read, opts, caller, nil, nil, walk_fn)
}

@(private)
node_bound :: #force_inline proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 16
}
