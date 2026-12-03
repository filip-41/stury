package html

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

@(private)
READ_STACK :: 48 * 1024

@(require_results)
validate :: #force_inline proc(src: []u8, spec := Spec.Html, opts := Options{}, allocator := context.allocator) -> tape.Error {
	hook.probe_stack(READ_STACK)
	switch spec {
	case .Html:     return validate_pieces(src, .Html, opts, {}, allocator) if opts.pieces != nil else validate_as(src, .Html, tape.read_lax(opts), opts, {}, allocator)
	case .Fragment: return validate_pieces(src, .Fragment, opts, {}, allocator) if opts.pieces != nil else validate_as(src, .Fragment, tape.read_lax(opts), opts, {}, allocator)
	}
	return tape.Bad_Option{"spec"}
}

@(require_results)
validate_fragment :: proc(src: []u8, fopts := Fragment_Options{}, opts := Options{}, allocator := context.allocator) -> tape.Error {
	hook.probe_stack(READ_STACK)
	return validate_pieces(src, .Fragment, opts, fopts, allocator) if opts.pieces != nil else validate_as(src, .Fragment, tape.read_lax(opts), opts, fopts, allocator)
}

@(require_results)
build :: #force_inline proc(src: []u8, spec := Spec.Html, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	hook.probe_stack(READ_STACK)
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	if opts.pieces != nil {
		if spec == .Html { return build_pieces(src, .Html, opts, {}, allocator) }
		return build_pieces(src, .Fragment, opts, {}, allocator)
	}
	return build_as_inner(src, spec, opts, {}, allocator)
}

@(require_results)
build_fragment :: proc(src: []u8, fopts := Fragment_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	hook.probe_stack(READ_STACK)
	if opts.pieces != nil { return build_pieces(src, .Fragment, opts, fopts, allocator) }
	return build_as_inner(src, .Fragment, opts, fopts, allocator)
}

@(require_results)
find :: #force_inline proc(src: []u8, path: []tape.Step, spec := Spec.Html, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Span_Answer, tape.Error) {
	hook.probe_stack(READ_STACK)
	lax := tape.read_lax(opts)
	switch spec {
	case .Html:
		if opts.pieces != nil { return find_pieces(src, path, .Html, read, opts, {}, allocator) }
		if lax { return find_as(src, path, .Html, true, read, opts, {}, allocator) }
		return find_as(src, path, .Html, false, read, opts, {}, allocator)
	case .Fragment:
		if opts.pieces != nil { return find_pieces(src, path, .Fragment, read, opts, {}, allocator) }
		if lax { return find_as(src, path, .Fragment, true, read, opts, {}, allocator) }
		return find_as(src, path, .Fragment, false, read, opts, {}, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

@(require_results)
find_fragment :: proc(src: []u8, path: []tape.Step, fopts := Fragment_Options{}, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Span_Answer, tape.Error) {
	hook.probe_stack(READ_STACK)
	if opts.pieces != nil { return find_pieces(src, path, .Fragment, read, opts, fopts, allocator) }
	if tape.read_lax(opts) { return find_as(src, path, .Fragment, true, read, opts, fopts, allocator) }
	return find_as(src, path, .Fragment, false, read, opts, fopts, allocator)
}

@(require_results)
scan :: #force_inline proc(src: []u8, demand: ^tape.Demand, spec := Spec.Html, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	hook.probe_stack(READ_STACK)
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	if opts.pieces != nil {
		if spec == .Html { return scan_pieces(src, demand, .Html, read, opts, {}, allocator) }
		return scan_pieces(src, demand, .Fragment, read, opts, {}, allocator)
	}
	return build_scan_once(src, demand, spec, read, opts, {}, allocator)
}

@(require_results)
scan_fragment :: proc(src: []u8, demand: ^tape.Demand, fopts := Fragment_Options{}, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	hook.probe_stack(READ_STACK)
	if opts.pieces != nil { return scan_pieces(src, demand, .Fragment, read, opts, fopts, allocator) }
	return build_scan_once(src, demand, .Fragment, read, opts, fopts, allocator)
}

walk :: proc(
	src: []u8, $S: Spec, opts: Options, h: ^$H, regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	allocator := context.allocator, fopts := Fragment_Options{},
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	#assert(.Walk not_in intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0))
	hook.probe_stack(READ_STACK)
	if err = tape.options_refused(&FORMATS[S], opts); err != nil { return }
	ctx := context
	if opts.pieces != nil { return piece_read(src, S, opts, fopts, h, regs, allocator, &ctx, on) }
	m: hook.Read_Budget
	a := hook.read_budget(&m, opts, allocator)
	tree_spec := Tree_Spec.Fragment if S == .Fragment else .Document
	if tape.read_lax(opts) {
		root_close, err, tolerated = walk_tree_text(src, tree_spec, opts, fopts, 0, true, h, regs, a, &ctx, on)
	} else {
		root_close, err, tolerated = walk_tree_text(src, tree_spec, opts, fopts, 0, false, h, regs, a, &ctx, on)
	}
	err = hook.memory_budget_error(&m.main, err)
	return
}

@(private)
parse_error_fault :: proc "contextless" (first: Parse_Error) -> tape.Fault {
	kind := tape.Fault_Kind.Bad_Char
	#partial switch first.detail {
	case .Eof_Before_Tag_Name, .Eof_In_Cdata, .Eof_In_Comment, .Eof_In_Doctype,
	     .Eof_In_Processing_Instruction, .Eof_In_Script_Html_Comment_Like_Text, .Eof_In_Tag:
		kind = .Truncated
	}
	return {at = first.at, rules = &RULES, kind = kind, detail = u8(first.detail)}
}

@(private)
validate_as :: proc(src: []u8, $S: Spec, lax: bool, opts: Options, fopts: Fragment_Options, allocator: runtime.Allocator) -> tape.Error {
	if e := tape.options_refused(&FORMATS[S], opts); e != nil { return e }
	if !tape.validate_dups(&FORMATS[S], opts) { return tape.Bad_Option{"dups"} }
	m: hook.Read_Budget
	a := hook.read_budget(&m, opts, allocator)
	scratch_local: hook.Memory_Budget
	tree_alloc := hook.scratch(opts, a, &scratch_local)
	tree_spec := Tree_Spec.Fragment if S == .Fragment else .Document
	t, terr := build_tree(src, tree_spec, opts, fopts, 0, tree_alloc, .First)
	if terr != nil { return hook.memory_budget_error(&m.main, hook.memory_budget_error(&scratch_local, terr)) }
	defer tree_destroy(&t)
	if lax {
		if at, exceeded := check_tree_steps(&t, tree_spec, tape.read_steps(opts)); exceeded {
			return tape.Exceeded{at = at, kind = .Steps}
		}
	}
	return parse_error_fault(t.errors[0]) if len(t.errors) > 0 else nil
}

@(private)
Orig_Object :: struct { key_lo, obj_lo: u64, key_sp: u16, end: u64 }

@(private)
Build_Ctx :: struct {
	spec:          Spec,
	fopts:         Fragment_Options,
	kept:          Kept,
	scratch:       runtime.Allocator,
	scratch_local: hook.Memory_Budget,
}

@(private)
build_finish :: proc(doc: ^tape.Document, opts: Options, rules: ^tape.Rules) -> tape.Error {
	bctx := (^Build_Ctx)(context.user_ptr)
	track_dups := (opts.dups == .First || opts.dups == .Last) && len(bctx.kept.ends) > 0
	orig: []Orig_Object
	defer if orig != nil { delete(orig, bctx.scratch) }
	if track_dups {
		slice.sort_by(bctx.kept.ends[:], proc(a, b: tape.Html_End) -> bool { return a.node < b.node })
		o, oerr := make([]Orig_Object, len(bctx.kept.ends), bctx.scratch)
		if oerr != nil { tape.destroy(doc); return hook.memory_budget_error(&bctx.scratch_local, oerr) }
		orig = o
		for en, i in bctx.kept.ends { orig[i] = {doc.nodes[en.node - 1].lo, doc.nodes[en.node].lo, doc.nodes[en.node - 1].spelling, en.end} }
	}
	if e := build.builder_dups(doc, opts.dups, rules); e != nil { return e }
	if track_dups && .Dropped in doc.flags { remap_end_entries(doc, orig, &bctx.kept) }
	if !seal_state(doc, &bctx.kept, doc.allocator) { tape.destroy(doc); return runtime.Allocator_Error.Out_Of_Memory }
	return nil
}

@(private)
build_as_inner :: proc(src: []u8, spec: Spec, opts: Options, fopts: Fragment_Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	bctx := Build_Ctx{spec = spec, fopts = fopts}
	bctx.scratch = hook.scratch(opts, caller, &bctx.scratch_local)
	xo, _ := opts.format.(tape.Xml_Options)
	bctx.kept = Kept{infer = xo.infer}
	bctx.kept.ends.allocator, bctx.kept.texts.allocator, bctx.kept.pieces.allocator, bctx.kept.open.allocator = bctx.scratch, bctx.scratch, bctx.scratch, bctx.scratch
	defer kept_destroy(&bctx.kept)
	context.user_ptr = &bctx
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		context = ctx^
		bctx := (^Build_Ctx)(ctx.user_ptr)
		tree_local: hook.Memory_Budget
		tree_scratch := hook.scratch(opts, a, &tree_local)
		tree_spec := Tree_Spec.Fragment if bctx.spec == .Fragment else .Document
		t, terr := build_tree(src, tree_spec, opts, bctx.fopts, 0, tree_scratch, .None)
		if terr != nil { return 0, hook.memory_budget_error(&tree_local, terr), false }
		defer tree_destroy(&t)
		steps := tape.read_steps(opts)
		r := emit_tree_walk(&t, tree_spec, opts, h, regs, steps, &bctx.kept, true, build.builder_hook_facts) if tape.read_lax(opts) else emit_tree_walk(&t, tree_spec, opts, h, regs, steps, &bctx.kept, false, build.builder_hook_facts)
		root_close, werr, _ := hook.walk_error(hook.Walk_Result(r), &RULES)
		return root_close, hook.memory_budget_error(&bctx.scratch_local, hook.memory_budget_error(&tree_local, werr)), false
	}
	return build.read_build(src, &FORMATS[spec], &RULES, opts, caller, node_bound, walk, build_finish, bytes_per_node = 10, reserve = false)
}

@(private, cold)
remap_end_entries :: proc(doc: ^tape.Document, orig: []Orig_Object, k: ^Kept) {
	clear(&k.ends)
	oi := 0
	for node, idx in doc.nodes {
		if idx == 0 || node.kind != .Object { continue }
		kl, ks, ol := doc.nodes[idx - 1].lo, doc.nodes[idx - 1].spelling, node.lo
		for oi < len(orig) && (orig[oi].key_lo != kl || orig[oi].obj_lo != ol || orig[oi].key_sp != ks) { oi += 1 }
		if oi < len(orig) { append(&k.ends, tape.Html_End{node = tape.Node_Index(idx), end = orig[oi].end}); oi += 1 }
	}
}

@(private)
find_as :: #force_no_inline proc(src: []u8, path: []tape.Step, $S: Spec, $LAX: bool, read: tape.Read_Options, opts: Options, fopts: Fragment_Options, caller: runtime.Allocator) -> (tape.Span_Answer, tape.Error) {
	fopts_local := fopts
	context.user_ptr = &fopts_local
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		fo := (^Fragment_Options)(ctx.user_ptr)^
		return walk_tree_text(src, .Fragment if S == .Fragment else .Document, opts, fo, 0, LAX, h, regs, a, ctx, build.finder_key_skip_hook)
	}
	return build.read_find(src, path, &FORMATS[S], read, opts, caller, respell, nil, walk)
}

@(private)
build_scan_once :: proc(src: []u8, demand: ^tape.Demand, spec: Spec, read: tape.Read_Options, opts: Options, fopts: Fragment_Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	sctx := Build_Ctx{spec = spec, fopts = fopts}
	sctx.scratch = hook.scratch(opts, caller, &sctx.scratch_local)
	xo, _ := opts.format.(tape.Xml_Options)
	sctx.kept = Kept{infer = xo.infer}
	sctx.kept.ends.allocator, sctx.kept.texts.allocator, sctx.kept.pieces.allocator, sctx.kept.open.allocator = sctx.scratch, sctx.scratch, sctx.scratch, sctx.scratch
	defer kept_destroy(&sctx.kept)
	context.user_ptr = &sctx
	walk :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		context = ctx^
		sctx := (^Build_Ctx)(ctx.user_ptr)
		tree_local: hook.Memory_Budget
		tree_scratch := hook.scratch(opts, a, &tree_local)
		tree_spec := Tree_Spec.Fragment if sctx.spec == .Fragment else .Document
		t, terr := build_tree(src, tree_spec, opts, sctx.fopts, 0, tree_scratch, .None)
		if terr != nil { return 0, hook.memory_budget_error(&tree_local, terr), false }
		defer tree_destroy(&t)
		steps := tape.read_steps(opts)
		r := emit_tree_walk(&t, tree_spec, opts, h, regs, steps, &sctx.kept, true, build.scanner_key_skip_hook) if tape.read_lax(opts) else emit_tree_walk(&t, tree_spec, opts, h, regs, steps, &sctx.kept, false, build.scanner_key_skip_hook)
		root_close, werr, _ := hook.walk_error(hook.Walk_Result(r), &RULES)
		return root_close, hook.memory_budget_error(&sctx.scratch_local, hook.memory_budget_error(&tree_local, werr)), false
	}
	doc, err := build.read_scan(src, demand, &FORMATS[spec], read, opts, caller, nil, node_bound, walk)
	if err == nil && !seal_state(&doc, &sctx.kept, doc.allocator) {
		tape.destroy(&doc)
		return {}, runtime.Allocator_Error.Out_Of_Memory
	}
	return doc, err
}

@(private)
respell :: proc "contextless" (src: []u8, lo, hi: u64) -> u16 { return tape.infer_token(raw_data(src), lo, u32(hi - lo)).spelling }

@(private)
node_bound :: #force_inline proc "contextless" (src: []u8, _: u64) -> u64 { return 2 * u64(len(src)) + 32 }

@(private)
walk_tree_res :: proc "contextless" (
	src: []u8, tree_spec: Tree_Spec, opts: Options, fopts: Fragment_Options, lo: u64, $LAX: bool,
	h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), keep_state: ^Kept = nil,
) -> (hook.Walk_Result, bool) {
	context = ctx^
	scratch_local: hook.Memory_Budget
	t, terr := build_tree(src, tree_spec, opts, fopts, lo, hook.scratch(opts, allocator, &scratch_local), .None)
	if terr != nil {
		if scratch_local.refused && scratch_local.peer != nil { scratch_local.peer.refused = true }
		#partial switch ev in hook.memory_budget_error(&scratch_local, terr) {
		case tape.Exceeded:
			#partial switch ev.kind {
			case .Depth:     return hook.walk_result(ev.at, hook.WALK_TOO_DEEP), false
			case .Steps:     return hook.walk_result(ev.at, hook.WALK_STEPS), false
			case .Expansion: return hook.walk_result(ev.at, hook.WALK_EXPANSION), false
			case .Nodes, .Memory: return hook.walk_result(ev.at, hook.WALK_NO_MEMORY), false
			}
		case tape.Fault: return hook.walk_result(ev.at, u8(ev.kind), ev.detail), false
		}
		return hook.walk_result(lo, hook.WALK_NO_MEMORY), false
	}
	defer tree_destroy(&t)
	r := hook.Walk_Result(emit_tree_walk(&t, tree_spec, opts, h, regs, tape.read_steps(opts), keep_state, LAX, on))
	if scratch_local.refused && scratch_local.peer != nil { scratch_local.peer.refused = true }
	return r, false
}

@(private)
walk_tree_text :: proc "contextless" (
	src: []u8, tree_spec: Tree_Spec, opts: Options, fopts: Fragment_Options, lo: u64, $LAX: bool,
	h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), keep_state: ^Kept = nil,
) -> (u64, tape.Error, bool) {
	context = ctx^
	scratch_local: hook.Memory_Budget
	t, terr := build_tree(src, tree_spec, opts, fopts, lo, hook.scratch(opts, allocator, &scratch_local), .None)
	if terr != nil {
		return 0, hook.memory_budget_error(&scratch_local, terr), false
	}
	defer tree_destroy(&t)
	r := emit_tree_walk(&t, tree_spec, opts, h, regs, tape.read_steps(opts), keep_state, LAX, on)
	at, walk_err, _ := hook.walk_error(hook.Walk_Result(r), &RULES)
	return at, hook.memory_budget_error(&scratch_local, walk_err), false
}
