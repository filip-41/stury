package properties

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Java `.properties` (`java.util.Properties`) configuration format codec.
// Single-pass zero-allocation streaming walk over flat `key = value` / `key: value` / `key value` files
// with `\` line continuations, `\uXXXX` (including UTF-16 surrogate pairs), and `#`/`!` line comments.

Spec :: enum u8 {
	Properties,
}

Options :: tape.Options

ID :: tape.FORMAT_ID_PROPERTIES
@(private)
CAPS :: tape.Caps{} // `.Names_Ahead` is intentionally omitted because `validate` is strictly zero-allocation.
@(private)
FACTS :: tape.Facts{.Comment, .Comment_Foot, .Style}

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.Properties = {
		name      = "properties",
		id        = ID,
		facts     = FACTS,
		caps      = CAPS,
		dups      = .Last,
		decode    = text_decoded,
		number    = tape.number_strict,
		same_text = same_text,
		key_hash  = key_hash,
		room      = tape.room_lax,
		close_end = close_end,
	},
}

// The format handle of `spec`, or nil for a `spec` out of range.
as :: proc "contextless" (spec := Spec.Properties) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// The runtime read dispatch table of `spec`, or nil for a `spec` out of range.
reads :: proc "contextless" (spec := Spec.Properties) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec <= max(Spec) else nil
}

// Writes the message of `err` for `src` into `buf` and returns it, led by its line and column.
error_message :: proc "contextless" (buf: []u8, err: tape.Error, src: []u8) -> string {
	return tape.error_message(buf, err, src, as(.Properties))
}

// Validates `src` as Java `.properties` with zero heap allocations.
@(require_results)
validate :: #force_inline proc(src: []u8, spec := Spec.Properties, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if e := read_refused(spec, opts); e != nil {
		return e
	}
	if walk_lax(opts) {
		return validate_as(src, true, opts, allocator)
	}
	return validate_as(src, false, opts, allocator)
}

// Builds a `tape.Document` from `src` (root flat `.Object` of string values and `#`/`!` comments).
@(require_results)
build :: #force_inline proc(src: []u8, spec := Spec.Properties, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if e := read_refused(spec, opts); e != nil {
		return {}, e
	}
	if walk_lax(opts) {
		return build_as(src, true, opts, allocator)
	}
	return build_as(src, false, opts, allocator)
}

// Builds a partial `tape.Document` containing only the nodes reached by `demand`.
@(require_results)
scan :: #force_inline proc(src: []u8, demand: ^tape.Demand, spec := Spec.Properties, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if e := read_refused(spec, opts); e != nil {
		return {}, e
	}
	if walk_lax(opts) {
		return scan_as(src, demand, true, read, opts, allocator)
	}
	return scan_as(src, demand, false, read, opts, allocator)
}

@(private)
read_refused :: #force_inline proc "contextless" (spec: Spec, opts: Options) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	return nil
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
	return ops_build.read_validate(src, &FORMATS[.Properties], opts, allocator, max(int), w)
}

@(private = "file")
build_as :: #force_no_inline proc(src: []u8, $LAX: bool, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	w :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, ops_build.builder_hook_facts)
	}
	doc, err := ops_build.read_build(src, &FORMATS[.Properties], &RULES, opts, caller, node_bound, w, ops_build.builder_finish_dups)
	return ops_build.spelled_present(doc, err)
}

@(private = "file")
scan_as :: #force_no_inline proc(src: []u8, demand: ^tape.Demand, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	w :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, ops_build.scanner_key_skip_hook)
	}
	doc, err := ops_build.read_scan(src, demand, &FORMATS[.Properties], read, opts, caller, nil, node_bound, w)
	return ops_build.spelled_present(doc, err)
}

// Maximum nodes a `.properties` input of `src` can produce: root object plus at most one (key, value) pair per 2 bytes (`K\n`).
@(private)
node_bound :: #force_inline proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 8
}

// Closing byte offset of container node `at` (only the root `.Object` is a container in `.properties`).
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if at == tape.ROOT {
		if len(doc.nodes) == 0 || (doc.root_close == 0 && (len(doc.src) > 0 || doc.flags & {.Cut, .Stopped} != {})) || doc.root_close > u64(len(doc.src)) {
			return 0, false
		}
		return doc.root_close, true
	}
	return 0, false
}
