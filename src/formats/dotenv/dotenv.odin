package dotenv

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// dotenv (`.env`) configuration format codec.
// Single-pass zero-allocation streaming walk over flat `KEY=VALUE` environment files.

Spec :: enum u8 {
	Dotenv,
}

Options :: tape.Options

ID :: tape.FORMAT_ID_DOTENV
CAPS :: tape.Caps{}
FACTS :: tape.COMMENTS + {.Style}

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.Dotenv = {
		name      = "dotenv",
		id        = ID,
		facts     = FACTS,
		caps      = CAPS,
		dups      = .Last,
		decode    = text_decoded,
		number    = tape.number_strict,
		same_text = same_text,
		key_hash  = key_hash,
		room      = decode_room,
		bounds    = bounds,
		close_end = close_end,
	},
}

// The format handle of `spec`, or nil for a `spec` out of range.
as :: proc "contextless" (spec := Spec.Dotenv) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// The runtime read dispatch table of `spec`, or nil for a `spec` out of range.
reads :: proc "contextless" (spec := Spec.Dotenv) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, find, scan, Records, records_open, records_validate, records_find, records_scan) if spec <= max(Spec) else nil
}

// Validates `src` as dotenv with zero heap allocations.
@(require_results)
validate :: #force_inline proc(src: []u8, spec := Spec.Dotenv, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	if walk_lax(opts) {
		return validate_as(src, true, opts, allocator)
	}
	return validate_as(src, false, opts, allocator)
}

// Builds a `tape.Document` from `src` (root flat `.Object` of string values, comments, and quoting styles).
@(require_results)
build :: #force_inline proc(src: []u8, spec := Spec.Dotenv, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	if walk_lax(opts) {
		return build_as(src, true, opts, allocator)
	}
	return build_as(src, false, opts, allocator)
}

// Finds the value `path` reaches in `src` without building a document.
// With `opts.dups == .First` and `read.stop_early == true`, stops immediately upon matching without reading the rest of `src`.
@(require_results)
find :: #force_inline proc(src: []u8, path: []tape.Step, spec := Spec.Dotenv, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Span_Answer, tape.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	if walk_lax(opts) {
		return find_as(src, path, true, read, opts, allocator)
	}
	return find_as(src, path, false, read, opts, allocator)
}

// Builds a partial `tape.Document` containing only the nodes reached by `demand`.
@(require_results)
scan :: #force_inline proc(src: []u8, demand: ^tape.Demand, spec := Spec.Dotenv, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	if walk_lax(opts) {
		return scan_as(src, demand, true, read, opts, allocator)
	}
	return scan_as(src, demand, false, read, opts, allocator)
}

// Walks `src` as dotenv directly into hook `h` (`on`) in a single zero-allocation pass.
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
	if e := tape.options_refused(&FORMATS[S], opts); e != nil {
		return 0, e, false
	}
	if opts.pieces != nil {
		return 0, tape.Bad_Option{"pieces"}, false
	}
	ctx := context
	if walk_lax(opts) {
		return walk_text(src, true, opts, h, regs, allocator, &ctx, on)
	}
	return walk_text(src, false, opts, h, regs, allocator, &ctx, on)
}

@(private)
walk_lax :: #force_inline proc "contextless" (opts: Options) -> bool {
	return opts.budget.steps != 0 || opts.budget.nodes != 0
}

@(private = "file")
validate_as :: #force_no_inline proc(src: []u8, $LAX: bool, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	w :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, hook.no_hook)
	}
	// `walk_text` never allocates, so pass `max(int)` to skip building a context frame.
	return ops_build.read_validate(src, &FORMATS[.Dotenv], opts, allocator, max(int), w)
}

@(private = "file")
build_as :: #force_no_inline proc(src: []u8, $LAX: bool, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	w :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, ops_build.builder_hook_facts)
	}
	doc, err := ops_build.read_build(src, &FORMATS[.Dotenv], &RULES, opts, caller, node_bound, w, ops_build.builder_finish_dups)
	return spelled_present(doc, err)
}

@(private = "file")
find_as :: #force_no_inline proc(src: []u8, path: []tape.Step, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Span_Answer, tape.Error) {
	w :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, ops_build.finder_key_skip_hook)
	}
	return ops_build.read_find(src, path, &FORMATS[.Dotenv], read, opts, caller, nil, nil, w)
}

@(private = "file")
scan_as :: #force_no_inline proc(src: []u8, demand: ^tape.Demand, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	w :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, ops_build.scanner_key_skip_hook)
	}
	doc, err := ops_build.read_scan(src, demand, &FORMATS[.Dotenv], read, opts, caller, nil, node_bound, w)
	return spelled_present(doc, err)
}

// Maximum nodes a dotenv input of `src` can produce: root object plus at most one (key, value) pair per 2 bytes (`K=`).
@(private)
node_bound :: #force_inline proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 8
}

// Closing byte offset of container node `at` (only the root `.Object` is a container in dotenv).
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	return 0, false
}

// Marks `.Styles` and `.Style` presence on a completed dotenv document.
@(private)
spelled_present :: proc "contextless" (doc: tape.Document, err: tape.Error) -> (tape.Document, tape.Error) {
	doc := doc
	if err != nil || len(doc.nodes) == 0 {
		return doc, err
	}
	doc.flags += {.Styles}
	doc.present += {.Style}
	return doc, nil
}
