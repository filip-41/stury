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
	resolved := edit.resolve_spec(ov, spec, opts, FIRST_ID) or_return
	return commit_dsv(ov, resolved, opts, allocator)
}

// Commits edits in `ov` and returns both the spliced `tape.Document` and the `Commit_Result`.
@(require_results)
commit_document :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, FIRST_ID) or_return
	res = commit_dsv(ov, resolved, opts, allocator) or_return
	dopts := dsv_options_of(ov.base, resolved)
	ctx := Dsv_Edit_Ctx{spec = resolved, dopts = dopts}
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {format = dopts}, custom_walker = dsv_walk_fragment_cb, custom_walker_data = &ctx) or_return
	return doc, res, nil
}

@(private = "file")
Dsv_Edit_Ctx :: struct {
	spec:  Spec,
	dopts: tape.Dsv_Options,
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

// Walks `src[range.lo:range.hi]` as a single DSV cell (including an empty cell) for incremental tape splicing.
@(private = "file")
dsv_walk_fragment_cb :: proc(data: rawptr, src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, allocator: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	_ = ctx
	dc := (^Dsv_Edit_Ctx)(data)
	sub := src[range.lo:range.hi]
	if len(sub) == 0 {
		out_nodes := make([]tape.Node, 1, allocator) or_return
		out_nodes[0] = tape.Node{lo = range.lo, kind = .Null if dc.dopts.infer else .String, role = .Value}
		return {nodes = out_nodes, allocator = allocator}, nil
	}
	cell_opts := dc.dopts
	cell_opts.no_header = true
	d := build(sub, dc.spec, {format = cell_opts}, allocator) or_return
	ft = edit.shift_fragment_tape(&d, range.lo, 2, 0, allocator) or_return
	return ft, nil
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
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled as a DSV cell")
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
