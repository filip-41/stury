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

@(private)
ID :: tape.FORMAT_ID_HCL
@(private)
CAPS :: tape.Caps{.Names_Ahead, .Json_Numbers, .Plain_Exprs}
@(private)
FACTS :: tape.COMMENTS + {.Style, .Template_Syntax}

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
		number    = hcl_number,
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
	return tape.format_reads(Spec, ID, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec <= max(Spec) else nil
}

// Writes the message of `err`, an error of a read of `src`, into `buf` and returns it, led by its line and column.
error_message :: proc "contextless" (buf: []u8, err: tape.Error, src: []u8) -> string {
	return tape.error_message(buf, err, src, as(.Hcl))
}

@(private = "file")
read_refused :: #force_inline proc "contextless" (spec: Spec, opts: Options) -> tape.Error {
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	return nil
}

// Validates `src` as HCL2, returning nil on success or the first syntax/budget error.
@(require_results)
validate :: #force_inline proc(src: []u8, spec := Spec.Hcl, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if e := read_refused(spec, opts); e != nil {
		return e
	}
	return validate_as(src, true, opts, allocator) if tape.read_lax(opts) else validate_as(src, false, opts, allocator)
}

// Builds a queryable `tape.Document` for HCL2 input `src` with comments preserved as facts.
@(require_results)
build :: #force_inline proc(src: []u8, spec := Spec.Hcl, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if e := read_refused(spec, opts); e != nil {
		return {}, e
	}
	if tape.read_lax(opts) {
		return build_as(src, true, opts, allocator)
	}
	return build_as(src, false, opts, allocator)
}

// Scans HCL2 input `src`, retaining only nodes reached by `demand`.
@(require_results)
scan :: #force_inline proc(src: []u8, demand: ^tape.Demand, spec := Spec.Hcl, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if e := read_refused(spec, opts); e != nil {
		return {}, e
	}
	if read.stop_early {
		return {}, tape.Bad_Option{"stop_early"}
	}
	if tape.read_lax(opts) {
		return scan_as(src, demand, true, read, opts, allocator)
	}
	return scan_as(src, demand, false, read, opts, allocator)
}

// Walks HCL2 input `src` directly into hook `h` from registers `regs`.
walk :: proc(
	src: []u8,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	allocator := context.allocator,
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	#assert(.Walk not_in intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0))
	if e := read_refused(.Hcl, opts); e != nil {
		return 0, e, false
	}
	if e := tape.options_refused(&FORMATS[.Hcl], opts); e != nil {
		return 0, e, false
	}
	ctx := context
	if tape.read_lax(opts) {
		return walk_text(src, true, opts, h, regs, allocator, &ctx, on)
	}
	return walk_text(src, false, opts, h, regs, allocator, &ctx, on)
}

@(private = "file")
validate_as :: #force_no_inline proc(src: []u8, $LAX: bool, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, hook.no_hook)
	}
	return ops_build.read_validate(src, &FORMATS[.Hcl], opts, allocator, -1, walk_fn)
}

@(private = "file")
build_as :: #force_no_inline proc(src: []u8, $LAX: bool, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, ops_build.builder_hook_facts)
	}
	// Duplicate keys are rejected during `Hcl_Tree` construction, so no post-build duplicate scan is needed.
	return ops_build.read_build(src, &FORMATS[.Hcl], &RULES, opts, caller, ops_build.default_node_bound, walk_fn, nil, max(int))
}

@(private = "file")
scan_as :: #force_no_inline proc(src: []u8, demand: ^tape.Demand, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, ops_build.scanner_key_skip_hook)
	}
	return spelled_present(ops_build.read_scan(src, demand, &FORMATS[.Hcl], read, opts, caller, nil, ops_build.default_node_bound, walk_fn))
}
