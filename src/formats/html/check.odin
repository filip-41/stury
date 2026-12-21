// Streaming HTML5 schema validation over the format walk.
package html

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import schema_check "stury:lib/schema/check"

@(private = "file", require_results)
extract_html_xml_opts :: #force_inline proc "contextless" (f: tape.Format_Options) -> (xo: tape.Xml_Options, ok: bool) {
	if f == nil {
		return {}, true
	}
	xo, ok = f.(tape.Xml_Options)
	return xo, ok && len(xo.root) == 0 && xo.arrays == .Auto
}

// Validates `src`, an HTML5 text of `spec`, against compiled schema `plan` by streaming tokens
// into `schema_check.Checker` without building a `tape.Document`.
// As with `walk`, late attributes merged onto an already-open `<html>`/`<body>` by a second tag
// are not retroactively spliced into earlier streamed tokens.
@(require_results)
check :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, spec := Spec.Html, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(hook.READ_STACK)
	xml_opts, fmt_ok := extract_html_xml_opts(opts.format)
	if !fmt_ok {
		return {valid = false, err = {kind = .Bad_Option, keyword = "format", walk_err = tape.Bad_Option{"format"}}}
	}
	switch spec {
	case .Html:
		return check_dispatch(src, plan, .Html, {}, opts, xml_opts, sink, allocator)
	case .Fragment:
		return check_dispatch(src, plan, .Fragment, {}, opts, xml_opts, sink, allocator)
	}
	return {valid = false, err = {kind = .Bad_Option, keyword = "spec"}}
}

// Streaming schema validation of an HTML5 fragment with explicit `fopts`.
@(require_results)
check_fragment :: proc(src: []u8, plan: ^schema_check.Plan, fopts := Fragment_Options{}, opts := schema_check.Options{}, sink: ^schema_check.Sink = nil, allocator := context.allocator) -> schema_check.Result {
	hook.probe_stack(hook.READ_STACK)
	xml_opts, fmt_ok := extract_html_xml_opts(opts.format)
	if !fmt_ok {
		return {valid = false, err = {kind = .Bad_Option, keyword = "format", walk_err = tape.Bad_Option{"format"}}}
	}
	return check_dispatch(src, plan, .Fragment, fopts, opts, xml_opts, sink, allocator)
}

@(private = "file")
check_dispatch :: #force_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, fopts: Fragment_Options, opts: schema_check.Options, xml_opts: tape.Xml_Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	if opts.dups == .Refuse {
		return check_as(src, plan, S, fopts, true, true, opts, xml_opts, sink, allocator)
	}
	when S == .Html {
		return check_as(src, plan, S, fopts, true, false, opts, xml_opts, sink, allocator) if opts.budget.steps != 0 else check_as(src, plan, S, fopts, false, false, opts, xml_opts, sink, allocator)
	} else {
		return check_as(src, plan, S, fopts, true, false, opts, xml_opts, sink, allocator)
	}
}

@(private = "file")
check_as :: #force_no_inline proc(src: []u8, plan: ^schema_check.Plan, $S: Spec, fopts: Fragment_Options, $LAX, $REFUSE: bool, opts: schema_check.Options, xml_opts: tape.Xml_Options, sink: ^schema_check.Sink, allocator: runtime.Allocator) -> schema_check.Result {
	walk_opts := Options{dups = opts.dups, budget = opts.budget, scratch = opts.scratch, seed = opts.seed, format = xml_opts if xml_opts != {} else nil}
	TREE_SPEC :: Tree_Spec.Fragment when S == .Fragment else Tree_Spec.Document
	when S == .Fragment {
		if fopts.context_name != "" || fopts.context_namespace != .Html || fopts.scripting {
			if plan == nil || len(plan.records) == 0 {
				return {valid = false, err = {kind = .Bad_Option, keyword = "plan"}}
			}
			doc, berr := build_fragment(src, fopts, walk_opts, opts.scratch if opts.scratch.procedure != nil else allocator)
			if berr != nil {
				kind := schema_check.Error_Kind.Walk
				at := u64(0)
				kw := ""
				switch e in berr {
				case runtime.Allocator_Error:
					kind = .No_Memory
				case tape.Bad_Option:
					kind = .Bad_Option
					kw = e.option
				case tape.Exceeded:
					kind = .Exceeded
					at = e.at
				case tape.Fault:
					at = e.at
				case tape.Piece_Gap:
					kind = .Walk
				}
				return {valid = false, err = {kind = kind, at = at, keyword = kw, walk_err = berr}, allocator = allocator}
			}
			defer tape.destroy(&doc)
			return schema_check.check_document(&doc, plan, opts, sink, allocator)
		}
	}
	when REFUSE {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Refusing_Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_tree_text(src, TREE_SPEC, opts, {}, 0, LAX, false, h, regs, a, ctx, schema_check.refusing_hook)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Refusing_Checker, walk)
	} else {
		walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^schema_check.Checker, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
			return walk_tree_text(src, TREE_SPEC, opts, {}, 0, LAX, false, h, regs, a, ctx, schema_check.checker_hook)
		}
		build_last :: proc(src: []u8, opts: Options, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return build(src, S, opts, a)
		}
		return schema_check.check_stream(src, plan, &FORMATS[S], opts, walk_opts, sink, allocator, schema_check.Checker, walk, build_last)
	}
}
