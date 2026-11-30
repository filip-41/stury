package json

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Byte-preserving JSON, JSONC, and JSON5 editing over `edit.Overlay`, reusing `json.write`
// for containers and complex values and incremental `walk_fragment` tape splicing.

Overlay :: edit.Overlay
Handle :: edit.Handle
Edit_Value :: edit.Edit_Value
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	res: Commit_Result,
	err: Edit_Error,
) {
	resolved := resolve_edit_spec(ov, spec, opts) or_return
	return commit_json(ov, resolved, opts, allocator)
}

commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	doc: tape.Document,
	res: Commit_Result,
	err: Edit_Error,
) {
	resolved := resolve_edit_spec(ov, spec, opts) or_return
	r := commit(ov, resolved, opts, allocator) or_return
	eff_opts := opts
	eff_opts.target = as(resolved)
	cb_ctx := Json_Spec_Budget{spec = resolved, budget = opts.budget}
	d, serr := edit.splice_document(ov.base, &r, eff_opts, json_walk_fragment_cb, &cb_ctx, json_full_build_cb, &cb_ctx, allocator)
	if serr != nil {
		edit.destroy_commit_result(&r)
		return {}, {}, serr
	}
	return d, r, nil
}

@(private = "file")
Json_Spec_Budget :: struct {
	spec:   Spec,
	budget: tape.Budget,
}

// Walks `src[range.lo:range.hi]` as a standalone JSON/JSONC/JSON5 value and shifts all offsets by `range.lo`.
@(private)
walk_fragment :: proc(
	src: []u8,
	range: edit.Byte_Range,
	ctx: edit.Fragment_Context,
	spec := Spec.Json,
	allocator := context.allocator,
) -> (
	ft: edit.Fragment_Tape,
	err: tape.Error,
) {
	eff_depth := ctx.budget.depth if ctx.budget.depth > 0 else u32(tape.DEFAULT_DEPTH)
	if ctx.base_depth > eff_depth {
		return {}, tape.Exceeded{kind = .Depth, at = range.lo}
	}
	b := ctx.budget
	b.depth = max(u32(1), eff_depth - ctx.base_depth)
	d := build(src[range.lo:range.hi], spec, {budget = b}, allocator) or_return
	sft, aerr := edit.shift_fragment_tape(&d, range.lo, 0, 0, allocator)
	if aerr != nil {
		return {}, aerr
	}
	return sft, nil
}

@(private = "file")
json_spec_of :: #force_inline proc "contextless" (f: ^tape.Format) -> (Spec, bool) {
	if f != nil && f.id >= tape.FORMAT_ID_JSON && f.id <= tape.FORMAT_ID_JSON + tape.Format_Id(max(Spec)) {
		return Spec(f.id - tape.FORMAT_ID_JSON), true
	}
	return .Json, false
}

@(private = "file")
resolve_edit_spec :: proc "contextless" (ov: ^Overlay, spec: Maybe(Spec), opts: Edit_Options) -> (Spec, Edit_Error) {
	if s, ok := spec.?; ok && s > max(Spec) {
		return .Json, tape.Bad_Option{"spec"}
	}
	if opts.target != nil {
		s, ok := json_spec_of(opts.target)
		if !ok {
			return .Json, tape.Bad_Option{"target"}
		}
		return s, nil
	}
	if s, ok := spec.?; ok {
		return s, nil
	}
	if ov != nil && ov.base != nil {
		if s, ok := json_spec_of(ov.base.format); ok {
			return s, nil
		}
	}
	return .Json, nil
}

@(private = "file")
json_walk_fragment_cb :: proc(
	data: rawptr,
	src: []u8,
	range: edit.Byte_Range,
	ctx: edit.Fragment_Context,
	allocator: runtime.Allocator,
) -> (edit.Fragment_Tape, tape.Error) {
	sb := (^Json_Spec_Budget)(data)^
	return walk_fragment(src, range, ctx, sb.spec, allocator)
}

@(private = "file")
json_full_build_cb :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	sb := (^Json_Spec_Budget)(data)^
	return build(src, sb.spec, {budget = sb.budget}, allocator)
}

@(private)
json_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Json_Compose_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private)
json_spell_key :: proc(spec: Spec, key: string, out: ^[dynamic]u8, quote: u8) -> edit.Error {
	if spec == .Json5 && quote == 0 && json5_ident(key) {
		append(out, key) or_return
		return nil
	}
	if spec == .Json5 && quote == '\'' {
		edit.append_quoted_escaped(out, key, '\'') or_return
	} else {
		append_json_string(out, key) or_return
	}
	return nil
}

@(private = "file")
json5_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for c, i in transmute([]u8)s {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$' || (i > 0 && c >= '0' && c <= '9')
		if !ok {
			return false
		}
	}
	return true
}

@(private = "file")
append_json_string :: proc(out: ^[dynamic]u8, s: string) -> runtime.Allocator_Error #no_bounds_check {
	raw := transmute([]u8)s
	reserve(out, len(out) + len(raw) + 2) or_return
	append(out, '"') or_return
	run := 0
	for {
		i := escape_from(raw, run, 0)
		if i > run {
			append(out, ..raw[run:i]) or_return
		}
		if i >= len(raw) {
			break
		}
		esc: [8]u8 = ---
		en := escape_into(&esc[0], raw[i])
		append(out, ..esc[:en]) or_return
		run = i + 1
	}
	append(out, '"') or_return
	return nil
}

@(private = "file")
has_non_style_fact :: #force_inline proc "contextless" (facts: []edit.Fact_Override) -> bool {
	for f in facts {
		if f.kind != .Style {
			return true
		}
	}
	return false
}

// Spells overlay value `h` directly for common replaced scalars and base spans, falling back to
// `edit.materialize_subtree` + `json.write` for containers, `.Bytes`, non-finite floats, and complex facts.
@(private)
json_spell_value :: proc(
	spec: Spec,
	ov: ^Overlay,
	h: Handle,
	out: ^[dynamic]u8,
	indent: string,
	unit: string,
	eol: string,
	style: tape.Style,
) -> edit.Error {
	if n, ok := edit.get_node(ov, h); ok {
		if n.state == .Replaced && n.val.kind == .Raw {
			append(out, n.val.text) or_return
			return nil
		}
		if n.state == .Replaced && n.val.kind == .Base_Ref && n.val.base_ref != tape.NO_NODE && len(n.facts) == 0 {
			bf := ov.base.format
			same_compat := bf != nil && (bf.id == tape.FORMAT_ID_JSON || bf == as(spec))
			if same_compat {
				if blo, bhi, bok := edit.node_byte_span(ov.base, n.val.base_ref); bok && bhi <= u64(len(ov.base.src)) {
					if raw := ov.base.src[blo:bhi]; kernel.index_byte(raw, '\n') < 0 {
						append(out, ..raw) or_return
						return nil
					}
				}
			}
		}
		if n.state == .Replaced && !has_non_style_fact(n.facts[:]) {
			#partial switch n.val.kind {
			case .Null:
				append(out, "null") or_return
				return nil
			case .False:
				append(out, "false") or_return
				return nil
			case .True:
				append(out, "true") or_return
				return nil
			case .Int:
				buf: [24]u8 = ---
				nn := spell.put_i64(&buf[0], n.val.i)
				append(out, ..buf[:nn]) or_return
				return nil
			case .Uint:
				buf: [24]u8 = ---
				nn := spell.put_u64(&buf[0], n.val.u)
				append(out, ..buf[:nn]) or_return
				return nil
			case .Float:
				buf: [32]u8 = ---
				if nn, fok := spell.put_f64(&buf[0], n.val.f); fok {
					append(out, ..buf[:nn]) or_return
					return nil
				}
			case .String:
				if spec == .Json5 && style == .Single {
					edit.append_quoted_escaped(out, n.val.text, '\'') or_return
				} else {
					append_json_string(out, n.val.text) or_return
				}
				return nil
			}
		}
		// JSON5 single-quoted string override on a replaced (with non-style facts) or base string scalar.
		if spec == .Json5 && style == .Single {
			if n.state == .Replaced && n.val.kind == .String {
				edit.append_quoted_escaped(out, n.val.text, '\'') or_return
				return nil
			}
			if n.base != tape.NO_NODE && (ov.base.nodes[n.base].kind == .String || ov.base.nodes[n.base].kind == .Plain) {
				tk := edit.decode_node_text_tmp(ov.base, n.base, ov.allocator) or_return
				defer edit.free_tmp_text(tk, ov.allocator)
				edit.append_quoted_escaped(out, tk.text, '\'') or_return
				return nil
			}
		}
	}

	tmp_doc := edit.materialize_subtree(ov, h, tape.NO_NODE, {
		flags = {.Dedup_Keys, .Include_Root_Foot} if spec != .Json else {.Dedup_Keys},
	}, ov.allocator) or_return
	defer tape.destroy_document(&tmp_doc)

	wopts: Write_Options
	if len(unit) > 0 {
		if unit[0] == '\t' {
			wopts.tab = true
		} else {
			wopts.indent = u8(min(len(unit), 255))
		}
	}
	encoded, _, werr := write(&tmp_doc, spec, wopts, ov.allocator)
	if werr != nil {
		#partial switch e in werr {
		case runtime.Allocator_Error:
			return e
		case ops_write.Refused:
			return edit.refuse(.Unspellable_Value, "value cannot be spelled in target JSON spec", e.node)
		}
		return edit.refuse(.Unspellable_Value, "JSON write failed")
	}
	defer delete(encoded, ov.allocator)

	// Re-indent continuation lines by `indent` and normalize line endings to `eol` when multiline.
	if len(indent) == 0 && eol == "\n" {
		append(out, ..encoded) or_return
		return nil
	}
	start := 0
	for i := 0; i < len(encoded); i += 1 {
		if encoded[i] == '\n' {
			append(out, ..encoded[start:i]) or_return
			append(out, eol) or_return
			append(out, indent) or_return
			start = i + 1
		}
	}
	append(out, ..encoded[start:]) or_return
	return nil
}
