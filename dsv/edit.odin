package dsv

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Byte-preserving DSV (CSV, TSV, Plain) editing over `edit.Overlay`, reusing `dsv.write`
// for cell and table spelling and `walk_fragment` for incremental cell splicing.

Overlay :: edit.Overlay
Handle :: edit.Handle
Edit_Value :: edit.Edit_Value
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

// Commits edits in `ov` into fresh bytes in `allocator`, preserving untargeted rows, cells, and line endings.
@(require_results)
commit :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (res: Commit_Result, err: Edit_Error) {
	resolved := resolve_edit_spec(ov, spec, opts) or_return
	return commit_dsv(ov, resolved, opts, allocator)
}

// Commits edits in `ov` and returns both the spliced `tape.Document` and the `Commit_Result`.
@(require_results)
commit_document :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	resolved := resolve_edit_spec(ov, spec, opts) or_return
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
@(private, require_results)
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

@(private = "file")
dsv_spec_of :: #force_inline proc "contextless" (f: ^tape.Format) -> (Spec, bool) {
	if f != nil && f.id >= FIRST_ID && f.id <= FIRST_ID + tape.Format_Id(max(Spec)) {
		return Spec(f.id - FIRST_ID), true
	}
	return .Csv, false
}

@(private = "file", require_results)
resolve_edit_spec :: proc "contextless" (ov: ^Overlay, spec: Maybe(Spec), opts: Edit_Options) -> (Spec, Edit_Error) {
	if s, ok := spec.?; ok && s > max(Spec) {
		return .Csv, tape.Bad_Option{"spec"}
	}
	if opts.target != nil {
		s, ok := dsv_spec_of(opts.target)
		if !ok {
			return .Csv, tape.Bad_Option{"target"}
		}
		return s, nil
	}
	if s, ok := spec.?; ok {
		return s, nil
	}
	if ov != nil && ov.base != nil {
		if s, ok := dsv_spec_of(ov.base.format); ok {
			return s, nil
		}
	}
	return .Csv, nil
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

// Appends scalar cell bytes `b` directly into `out` under `(cx.cells, cx.dopts, cx.tables)`, matching single-cell
// `dsv.write` (`j = 0, started = false, keys = 0`) without materializing a temporary `tape.Document`.
@(private = "file")
append_dsv_cell_bytes :: proc(cx: ^Dsv_Compose_Cx, b: []u8, typed: bool, out: ^[dynamic]u8) -> Edit_Error {
	known_special := len(b) > 0 && has_special_tables(&cx.tables, cx.cells, b)
	if len(b) > 0 && ((!typed && !cx.tables.lead[b[0]]) || (typed && cx.tables.typed_plain)) && !known_special {
		append(out, ..b) or_return
		return nil
	}
	if len(b) <= 1024 {
		// Worst-case escaped/quoted expansion of <= 1024 B fits in ROOM_MAX (4096 B) with zero heap allocations.
		stack_buf: [ops_write.ROOM_MAX]u8 = ---
		wout := ops_write.Out{buf = &stack_buf[0], size = ops_write.ROOM_MAX}
		if !write_cell_spelled_out(&wout, cx.cells, cx.dopts, b, 0, false, 0, typed, known_special) {
			return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
		}
		append(out, ..stack_buf[:wout.cursor]) or_return
		return nil
	}
	wout: ops_write.Out
	ops_write.out_start(&wout, cx.allocator, {}, 0) or_return
	defer ops_write.out_drop(&wout)
	if !write_cell_spelled_out(&wout, cx.cells, cx.dopts, b, 0, false, 0, typed, known_special) {
		return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
	}
	if wout.err != nil {
		if aerr, ok := wout.err.(runtime.Allocator_Error); ok {
			return aerr
		}
		return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
	}
	append(out, ..wout.buf[:wout.cursor]) or_return
	return nil
}

// Spells a single scalar cell directly into `out` when `h` holds a replaced scalar `Edit_Value`, falling back to
// `materialize_subtree` + `dsv.write` only for `.Bytes`, `.Base_Ref`, or non-replaced handles.
@(private)
dsv_spell_cell :: proc(cx: ^Dsv_Compose_Cx, h: Handle, out: ^[dynamic]u8) -> Edit_Error {
	if h == edit.NO_HANDLE {
		return nil
	}
	if edit.node_kind(cx.ov, h) >= .Array {
		return edit.refuse(.Unspellable_Value, "DSV cell must be a scalar value")
	}
	if n, ok := edit.get_node(cx.ov, h); ok && n.state == .Replaced {
		num_buf: [32]u8 = ---
		#partial switch n.val.kind {
		case .Raw:
			append(out, n.val.text) or_return
			return nil
		case .Null:
			return nil
		case .True:
			if cx.tables.typed_plain {
				append(out, "true") or_return
				return nil
			}
			return append_dsv_cell_bytes(cx, transmute([]u8)string("true"), true, out)
		case .False:
			if cx.tables.typed_plain {
				append(out, "false") or_return
				return nil
			}
			return append_dsv_cell_bytes(cx, transmute([]u8)string("false"), true, out)
		case .Int:
			nn := spell.put_i64(&num_buf[0], n.val.i)
			if cx.tables.typed_plain {
				append(out, ..num_buf[:nn]) or_return
				return nil
			}
			return append_dsv_cell_bytes(cx, num_buf[:nn], true, out)
		case .Uint:
			nn := spell.put_u64(&num_buf[0], n.val.u)
			if cx.tables.typed_plain {
				append(out, ..num_buf[:nn]) or_return
				return nil
			}
			return append_dsv_cell_bytes(cx, num_buf[:nn], true, out)
		case .Float:
			nn, fok := spell.put_f64(&num_buf[0], n.val.f)
			if !fok {
				return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
			}
			if cx.tables.typed_plain {
				append(out, ..num_buf[:nn]) or_return
				return nil
			}
			return append_dsv_cell_bytes(cx, num_buf[:nn], true, out)
		case .Number_Text:
			b := transmute([]u8)n.val.text
			if tape.is_json_number(b) {
				if cx.tables.typed_plain {
					append(out, ..b) or_return
					return nil
				}
				return append_dsv_cell_bytes(cx, b, true, out)
			}
		case .String:
			if !cx.dopts.infer && len(n.val.text) == 0 {
				return nil
			}
			b := transmute([]u8)n.val.text
			if _, valid := kernel.utf8_valid_fast(b); !valid {
				return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
			}
			return append_dsv_cell_bytes(cx, b, false, out)
		}
	}
	tmp_doc := edit.materialize_subtree(cx.ov, h, tape.NO_NODE, {}, cx.allocator) or_return
	defer tape.destroy_document(&tmp_doc)
	cell_opts := cx.dopts
	cell_opts.no_header, cell_opts.crlf = true, false
	text, _, werr := write(&tmp_doc, cx.spec, {format = cell_opts}, cx.allocator)
	if werr != nil {
		#partial switch e in werr {
		case runtime.Allocator_Error:
			return e
		case ops_write.Refused:
			return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell", e.node)
		}
		return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
	}
	defer delete(text, cx.allocator)
	cell := text
	if len(cell) > 0 && cell[len(cell) - 1] == '\n' {
		cell = cell[:len(cell) - 1]
		if len(cell) > 0 && cell[len(cell) - 1] == '\r' {
			cell = cell[:len(cell) - 1]
		}
	}
	append(out, ..cell) or_return
	return nil
}
