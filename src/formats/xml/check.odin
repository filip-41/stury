// Streaming XML schema validation (`check`).
package xml

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"

// Validates `src`, an XML 1.0 text of `spec`, against compiled schema `plan` by streaming tokens
// directly into `schema_check.Checker` without building a `tape.Document`.
// Loads lazy DTD entity definitions via `FORMATS[.Xml].text_ext` when needed.
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Xml, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(hook.READ_STACK)
	xml_opts: tape.Xml_Options
	if opts.format != nil {
		xo, ok := opts.format.(tape.Xml_Options)
		if !ok || len(xo.root) > 0 || xo.arrays != .Auto {
			return {valid = false, err = {kind = .Bad_Option, keyword = "format", walk_err = tape.Bad_Option{"format"}}}
		}
		xml_opts = xo
	}
	switch spec {
	case .Xml:
		if opts.dups == .Refuse {
			return check_as(src, plan, .Xml, true, true, opts, xml_opts, sink, allocator)
		}
		return check_as(src, plan, .Xml, true, false, opts, xml_opts, sink, allocator) if opts.budget.steps != 0 else check_as(src, plan, .Xml, false, false, opts, xml_opts, sink, allocator)
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, $LAX, $REFUSE: bool, opts: schema_check.Options, xml_opts: tape.Xml_Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, seed = opts.seed, format = xml_opts}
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
			return build(src, S, opts, a)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_last)
	}
}
