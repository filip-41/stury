package edit

import "base:runtime"
import "stury:lib/core/tape"

// Shared format-edit helpers deduplicating spec resolution, write-error mapping,
// depth-budgeted fragment walking, and `commit_document` splicing across formats.

// Maps `f` back to its format-local `Spec` enum when `f.id` falls within `[base_id, base_id + max(S)]`.
@(private = "file", require_results)
spec_of :: #force_inline proc "contextless" ($S: typeid, f: ^tape.Format, base_id: tape.Format_Id) -> (S, bool) {
	if f != nil && f.id >= base_id && f.id - base_id <= tape.Format_Id(max(S)) {
		return S(f.id - base_id), true
	}
	return {}, false
}

// Resolves a format's target `Spec` from explicit `spec`, `opts.target`, `ov.base.format`, or `default_spec`.
@(require_results)
resolve_spec :: proc "contextless" (
	ov: ^Overlay,
	spec: Maybe($S),
	opts: Options,
	base_id: tape.Format_Id,
	default_spec := S(0),
) -> (S, Error) {
	if s, ok := spec.?; ok && s > max(S) {
		return {}, tape.Bad_Option{"spec"}
	}
	if opts.target != nil {
		s, ok := spec_of(S, opts.target, base_id)
		if !ok {
			return {}, tape.Bad_Option{"target"}
		}
		return s, nil
	}
	if s, ok := spec.?; ok {
		return s, nil
	}
	if ov != nil && ov.base != nil {
		if s, ok := spec_of(S, ov.base.format, base_id); ok {
			return s, nil
		}
	}
	return default_spec, nil
}

// Converts a `lib/ops/write.Error` into `edit.Error`. Polymorphic over `err` and `Refused` so
// `lib/ops/edit` stays decoupled from sibling `lib/ops/write`.
@(require_results)
convert_write_error :: proc "contextless" (err: $E, $Refused: typeid, refused_msg: string, fallback_msg := "") -> Error {
	#partial switch e in err {
	case runtime.Allocator_Error:
		return e
	case Refused:
		return refuse(.Unspellable_Value, refused_msg, e.node)
	case tape.Bad_Option:
		return e
	}
	return refuse(.Unspellable_Value, fallback_msg if len(fallback_msg) > 0 else refused_msg)
}

// Computes the fragment parse budget from `ctx`, rejecting fragments whose base depth exceeds the limit.
@(require_results)
fragment_budget :: proc "contextless" (ctx: Fragment_Context, at: u64, extra_depth: u32 = 0) -> (b: tape.Budget, err: tape.Error) {
	eff_depth := ctx.budget.depth if ctx.budget.depth > 0 else u32(tape.DEFAULT_DEPTH)
	if ctx.base_depth > eff_depth {
		return {}, tape.Exceeded{kind = .Depth, at = at}
	}
	b = ctx.budget
	rem := u64(max(u32(1), eff_depth - ctx.base_depth)) + u64(extra_depth)
	b.depth = u32(min(rem, u64(max(u32))))
	return b, nil
}

// Splices a committed result into a `tape.Document` for any format whose `build` matches
// `(src, spec, tape.Options, allocator)`. Destroys `res` on error. Uses the default depth-budgeted
// `walk_fragment` (optionally wrapped with `wrap_prefix` / `strip_nodes`) unless `custom_walker` is set.
@(require_results)
splice_commit :: proc(
	base: ^tape.Document,
	res: ^Commit_Result,
	target: ^tape.Format,
	opts: Options,
	spec: $S,
	build_fn: proc(src: []u8, spec: S, opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error),
	allocator: runtime.Allocator,
	full_opts := tape.Options{},
	frag_format: tape.Format_Options = nil,
	wrap_prefix := "",
	strip_nodes := 0,
	custom_walker: Fragment_Walker = nil,
	custom_walker_data: rawptr = nil,
) -> (doc: tape.Document, err: Error) {
	Ctx :: struct {
		spec:        S,
		build_fn:    proc(src: []u8, spec: S, opts: tape.Options, allocator: runtime.Allocator) -> (tape.Document, tape.Error),
		full_opts:   tape.Options,
		frag_format: tape.Format_Options,
		wrap_prefix: string,
		strip_nodes: int,
	}
	walk_cb :: proc(data: rawptr, src: []u8, range: Byte_Range, ctx: Fragment_Context, alloc: runtime.Allocator) -> (ft: Fragment_Tape, err: tape.Error) {
		c := (^Ctx)(data)
		extra := u32(1) if len(c.wrap_prefix) > 0 else u32(0)
		b := fragment_budget(ctx, range.lo, extra) or_return
		sub := src[range.lo:range.hi]
		in_buf := sub
		wrapped: []u8
		if len(c.wrap_prefix) > 0 {
			if len(c.wrap_prefix) > max(int) - len(sub) {
				return {}, .Out_Of_Memory
			}
			wrapped = alloc_exact_uninit(u8, len(c.wrap_prefix) + len(sub), alloc) or_return
			copy(wrapped[:len(c.wrap_prefix)], c.wrap_prefix)
			copy(wrapped[len(c.wrap_prefix):], sub)
			in_buf = wrapped
		}
		defer if wrapped != nil {
			delete(wrapped, alloc)
		}
		d := c.build_fn(in_buf, c.spec, {budget = b, format = c.frag_format}, alloc) or_return
		ft = shift_fragment_tape(&d, range.lo, c.strip_nodes, u64(len(c.wrap_prefix)), alloc) or_return
		return ft, nil
	}
	full_cb :: proc(data: rawptr, src: []u8, alloc: runtime.Allocator) -> (tape.Document, tape.Error) {
		c := (^Ctx)(data)
		return c.build_fn(src, c.spec, c.full_opts, alloc)
	}
	ctx := Ctx{
		spec        = spec,
		build_fn    = build_fn,
		full_opts   = full_opts,
		frag_format = frag_format,
		wrap_prefix = wrap_prefix,
		strip_nodes = strip_nodes,
	}
	eff_opts := opts
	eff_opts.target = target
	w := custom_walker if custom_walker != nil else Fragment_Walker(walk_cb)
	wdata := custom_walker_data if custom_walker != nil else rawptr(&ctx)
	d, serr := splice_document(base, res, eff_opts, w, wdata, full_cb, &ctx, allocator)
	if serr != nil {
		destroy_commit_result(res)
		return {}, serr
	}
	return d, nil
}

// Generic `Text_Composer.struct_emit` callback for composer contexts with `allocator`, `splices`, `eol`, and `dropped` fields.
make_struct_emit :: #force_inline proc "contextless" (
	$Cx: typeid,
	$walk: proc(cx: ^Cx, root: Handle) -> Error,
) -> proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> Error {
	return proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> Error {
		_ = doc
		cx := (^Cx)(user)
		cx.allocator, cx.splices, cx.eol = scratch, splices, eol
		if ov.root != NO_HANDLE {
			walk(cx, ov.root) or_return
		}
		dropped^ = cx.dropped
		return nil
	}
}
