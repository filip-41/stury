package dsv

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Byte-preserving DSV (CSV, TSV, Plain) editing over `edit.Overlay`, reusing `dsv.write`
// for cell and table spelling and `walk_fragment` for incremental cell splicing.

Overlay :: edit.Overlay
Handle :: edit.Handle
Edit_Value :: edit.Edit_Value
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: proc(ov: ^Overlay, doc: ^tape.Document, allocator := context.allocator) -> Edit_Error {
	return edit.init(ov, doc, allocator)
}

edit_destroy :: proc(ov: ^Overlay) {
	edit.destroy(ov)
}

// Commits edits in `ov` into fresh bytes in `allocator`, preserving untargeted rows, cells, and line endings.
@(require_results)
commit :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (res: Commit_Result, err: Edit_Error) {
	resolved := resolve_edit_spec(ov, spec, opts)
	return commit_dsv(ov, resolved, opts, allocator)
}

// Commits edits in `ov` and returns both the spliced `tape.Document` and the `Commit_Result`.
@(require_results)
commit_document :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	resolved := resolve_edit_spec(ov, spec, opts)
	r := commit(ov, resolved, opts, allocator) or_return
	ctx := Dsv_Edit_Ctx{spec = resolved, dopts = dsv_options_of(ov.base, resolved)}
	eff_opts := opts
	eff_opts.target = as(resolved)
	d, serr := edit.splice_document(ov.base, &r, eff_opts, dsv_walk_fragment_cb, &ctx, dsv_full_build_cb, &ctx, allocator)
	if serr != nil {
		edit.destroy_commit_result(&r)
		return {}, {}, serr
	}
	return d, r, nil
}

// Walks `src[range.lo:range.hi]` as a single DSV cell (including an empty cell) for incremental tape splicing.
@(require_results)
walk_fragment :: proc(src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, spec := Spec.Csv, dopts := tape.Dsv_Options{}, allocator := context.allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	_ = ctx
	sub := src[range.lo:range.hi]
	if len(sub) == 0 {
		out_nodes := make([]tape.Node, 1, allocator) or_return
		out_nodes[0] = tape.Node{lo = range.lo, kind = .Null if dopts.infer else .String, role = .Value}
		return {nodes = out_nodes, allocator = allocator}, nil
	}
	cell_opts := dopts
	cell_opts.no_header = true
	d := build(sub, spec, {format = cell_opts}, allocator) or_return
	ft = edit.shift_fragment_tape(&d, range.lo, 2, 0, allocator) or_return
	return ft, nil
}

@(private = "file")
Dsv_Edit_Ctx :: struct {
	spec:  Spec,
	dopts: tape.Dsv_Options,
}

@(private = "file", require_results)
resolve_edit_spec :: proc "contextless" (ov: ^Overlay, spec: Maybe(Spec), opts: Edit_Options) -> Spec {
	dsv_spec_of :: #force_inline proc "contextless" (f: ^tape.Format) -> Spec {
		return Spec(f.id - FIRST_ID) if f != nil && f.id >= FIRST_ID && f.id <= FIRST_ID + 2 else .Csv
	}
	if opts.target != nil {
		return dsv_spec_of(opts.target)
	}
	if s, ok := spec.?; ok {
		return s
	}
	return dsv_spec_of(ov.base.format) if ov != nil && ov.base != nil else .Csv
}

@(private, require_results)
dsv_options_of :: proc "contextless" (doc: ^tape.Document, spec: Spec) -> (d: tape.Dsv_Options) {
	if doc != nil && doc.ext != nil {
		if tex, ok := doc.ext.format.(tape.Tabular_Ext); ok {
			d = tex.options
			if doc.format != as(spec) {
				d.delimiter = 0
			}
		}
	}
	d.delimiter = spec_delimiter(spec, d.delimiter)
	return
}

@(private = "file")
dsv_walk_fragment_cb :: proc(data: rawptr, src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, allocator: runtime.Allocator) -> (edit.Fragment_Tape, tape.Error) {
	dc := (^Dsv_Edit_Ctx)(data)
	return walk_fragment(src, range, ctx, dc.spec, dc.dopts, allocator)
}

@(private = "file")
dsv_full_build_cb :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	dc := (^Dsv_Edit_Ctx)(data)
	return build(src, dc.spec, {format = dc.dopts}, allocator)
}
