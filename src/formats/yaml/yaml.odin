package yaml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import build_ops "stury:lib/ops/build"
import schema_check "stury:lib/schema/check"

// Public YAML 1.2 entry points: `validate`, `build`, `scan`, `check`, `walk`, and `error_message`.


// Writes the message of `err`, an error of a read of `src`, into `buf` and returns it, led by its line and column.
error_message :: proc "contextless" (buf: []u8, err: tape.Error, src: []u8) -> string {
	return tape.error_message(buf, err, src, as(.Yaml_1_2))
}

@(private, require_results)
extract_yaml_opts :: #force_inline proc "contextless" (f: tape.Format_Options) -> (y: tape.Yaml_Options, ok: bool) {
	if f == nil {
		return {}, true
	}
	y, ok = f.(tape.Yaml_Options)
	return y, ok && y.dialect <= max(tape.Yaml_Dialect)
}

@(require_results)
validate :: #force_inline proc(src: []u8, spec := Spec.Yaml_1_2, opts := Options{}, allocator := context.allocator) -> tape.Error {
	hook.probe_stack(hook.READ_STACK)
	lax := tape.read_lax(opts)
	switch effective_spec(spec, opts) {
	case .Yaml_1_2:   return validate_as(src, .Yaml_1_2, true, opts, allocator) if lax else validate_as(src, .Yaml_1_2, false, opts, allocator)
	case .Yaml_Merge: return validate_as(src, .Yaml_Merge, true, opts, allocator) if lax else validate_as(src, .Yaml_Merge, false, opts, allocator)
	}
	return tape.Bad_Option{"spec"}
}

@(require_results)
build :: #force_inline proc(src: []u8, spec := Spec.Yaml_1_2, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	hook.probe_stack(hook.READ_STACK)
	lax := tape.read_lax(opts)
	switch effective_spec(spec, opts) {
	case .Yaml_1_2:
		if lax { return build_as(src, .Yaml_1_2, true, opts, allocator) }
		return build_as(src, .Yaml_1_2, false, opts, allocator)
	case .Yaml_Merge:
		if lax { return build_as(src, .Yaml_Merge, true, opts, allocator) }
		return build_as(src, .Yaml_Merge, false, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

@(require_results)
scan :: #force_inline proc(src: []u8, demand: ^tape.Demand, spec := Spec.Yaml_1_2, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	hook.probe_stack(hook.READ_STACK)
	lax := tape.read_lax(opts)
	switch effective_spec(spec, opts) {
	case .Yaml_1_2:
		if lax { return scan_as(src, demand, .Yaml_1_2, true, read, opts, allocator) }
		return scan_as(src, demand, .Yaml_1_2, false, read, opts, allocator)
	case .Yaml_Merge:
		if lax { return scan_as(src, demand, .Yaml_Merge, true, read, opts, allocator) }
		return scan_as(src, demand, .Yaml_Merge, false, read, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

// Validates `src`, a YAML text of `spec`, against compiled schema `plan` by streaming tokens directly into
// `schema_check.Checker` without building a `tape.Document`.
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Yaml_1_2, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(hook.READ_STACK)
	yaml_opts, fmt_ok := extract_yaml_opts(opts.format)
	if !fmt_ok {
		return {valid = false, err = {kind = .Bad_Option, keyword = "format", walk_err = tape.Bad_Option{"format"}}}
	}
	switch effective_spec_yaml(spec, yaml_opts) {
	case .Yaml_1_2:
		return check_spec(src, plan, .Yaml_1_2, opts, sink, allocator, yaml_opts)
	case .Yaml_Merge:
		return check_spec(src, plan, .Yaml_Merge, opts, sink, allocator, yaml_opts)
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

@(private = "file")
check_spec :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, opts: schema_check.Options, sink: ^schema_check.Sink, allocator: runtime.Allocator, yaml_opts: tape.Yaml_Options) -> schema_check.Result {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, format = yaml_opts, scratch = opts.scratch, seed = opts.seed}
	if e := tape.options_refused(&FORMATS[S], walk_opts); e != nil {
		return {valid = false, err = {kind = .Bad_Option, keyword = "format", walk_err = e}}
	}
	if opts.dups == .Refuse {
		return check_as(src, plan, S, true, true, opts, walk_opts, sink, allocator) if opts.budget.steps != 0 else check_as(src, plan, S, false, true, opts, walk_opts, sink, allocator)
	}
	return check_as(src, plan, S, true, false, opts, walk_opts, sink, allocator) if opts.budget.steps != 0 else check_as(src, plan, S, false, false, opts, walk_opts, sink, allocator)
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, $LAX, $REFUSE: bool, opts: schema_check.Options, walk_opts: Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	when REFUSE {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Refusing_Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.refusing_hook)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Refusing_Checker, walk)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_text(src, S, LAX, opts, h, regs, a, ctx, schema_check.checker_hook)
		}
		build_last :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return build_as(src, S, LAX, opts, a)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_last)
	}
}

walk :: proc(src: []u8, $S: Spec, opts: Options, h: ^$H, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), allocator := context.allocator) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	#assert(.Walk not_in intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0))
	switch effective_spec(S, opts) {
	case .Yaml_1_2:   return walk_as(src, .Yaml_1_2, opts, h, regs, on, allocator)
	case .Yaml_Merge: return walk_as(src, .Yaml_Merge, opts, h, regs, on, allocator)
	}
	return 0, tape.Bad_Option{"spec"}, false
}

@(private = "file")
walk_as :: proc(src: []u8, $S: Spec, opts: Options, h: ^$H, regs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), allocator: runtime.Allocator) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	if e := tape.options_refused(&FORMATS[S], opts); e != nil { return 0, e, false }
	hook.probe_stack(hook.READ_STACK)
	ctx := context
	if opts.pieces != nil {
		return piece_read(src, S, opts, h, regs, allocator, &ctx, on, allow_empty = true, check_tail = true, allow_complex = true)
	}
	if opts.budget.steps != 0 {
		return walk_text(src, S, true, opts, h, regs, allocator, &ctx, on, 0, allow_empty = true, check_tail = true, allow_complex = true)
	}
	return walk_text(src, S, false, opts, h, regs, allocator, &ctx, on, 0, allow_empty = true, check_tail = true, allow_complex = true)
}

@(private)
validate_as :: #force_no_inline proc(src: []u8, $S: Spec, $LAX: bool, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	when LAX { if opts.pieces != nil { return validate_pieces(src, S, opts, allocator) } }
	run :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return validate_stream_from(src, 0, tape.read_steps(opts), S, LAX, opts, h, regs, a, ctx)
	}
	return build_ops.read_validate(src, &FORMATS[S], opts, allocator, -1, run)
}

@(private = "file")
build_run :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^build_ops.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context, $S: Spec, $LAX: bool) -> (u64, tape.Error, bool) {
	return walk_text(src, S, LAX, opts, h, regs, a, ctx, build_ops.builder_hook_facts)
}

@(private)
build_as :: #force_no_inline proc(src: []u8, $S: Spec, $LAX: bool, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	when LAX { if opts.pieces != nil { return build_pieces(src, S, opts, caller) } }
	run :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^build_ops.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return build_run(src, opts, h, regs, a, ctx, S, LAX)
	}
	dated := dialect_of(opts) == .Yaml_1_1
	def_exp := yaml_default_expansion(u64(len(src)))
	if opts.budget.expansion > def_exp || u64(opts.budget.nodes) > def_exp {
		doc, err := build_ops.read_build(src, &FORMATS[S], &RULES, opts, caller, node_bound_expanded, run, build_ops.builder_finish_dups, 4, reserve = false)
		return spelled_present(doc, err, dated)
	}
	doc, err := build_ops.read_build(src, &FORMATS[S], &RULES, opts, caller, node_bound_alias, run, build_ops.builder_finish_dups, 4, reserve = false)
	return spelled_present(doc, err, dated)
}

@(private)
scan_as :: #force_no_inline proc(src: []u8, demand: ^tape.Demand, $S: Spec, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	when LAX { if opts.pieces != nil && tape.path_dups(&FORMATS[S], opts) { return scan_pieces(src, demand, S, read, opts, caller) } }
	run :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^build_ops.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, S, LAX, opts, h, regs, a, ctx, build_ops.scanner_key_skip_hook)
	}
	doc, err := build_ops.read_scan(src, demand, &FORMATS[S], read, opts, caller, nil, node_bound_alias, run)
	return spelled_present(doc, err, dialect_of(opts) == .Yaml_1_1)
}

@(private)
node_bound_alias :: #force_inline proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 16 + yaml_default_expansion(u64(len(src)))
}

@(private)
node_bound_expanded :: #force_inline proc "contextless" (_: []u8, _: u64) -> u64 {
	return u64(tape.NO_NODE) - 1
}
