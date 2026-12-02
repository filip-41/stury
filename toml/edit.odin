package toml

import "base:runtime"
import "core:math"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Byte-preserving TOML 1.0 / 1.1 editing over `edit.Overlay`, reusing `toml.write` for value spelling
// and full-document reflow, and `walk_fragment` for incremental document splicing.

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
	return commit_section(ov, resolved, opts, allocator)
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
	r := commit_section(ov, resolved, opts, allocator) or_return
	eff_opts := opts
	eff_opts.target = as(resolved)
	cb_ctx := Toml_Spec_Budget{spec = resolved, budget = opts.budget}
	d, serr := edit.splice_document(ov.base, &r, eff_opts, toml_walk_fragment_cb, &cb_ctx, toml_full_build_cb, &cb_ctx, allocator)
	if serr != nil {
		edit.destroy_commit_result(&r)
		return {}, {}, serr
	}
	return d, r, nil
}

@(private = "file")
Toml_Spec_Budget :: struct {
	spec:   Spec,
	budget: tape.Budget,
}

// Walks `src[range.lo:range.hi]` as a single TOML value via a 2-byte `v=` wrapper and shifts
// every node, fact, and count offset to match `range.lo`.
@(private)
walk_fragment :: proc(
	src: []u8,
	range: edit.Byte_Range,
	ctx: edit.Fragment_Context,
	spec := Spec.Toml_1_1,
	allocator := context.allocator,
) -> (
	ft: edit.Fragment_Tape,
	err: tape.Error,
) {
	eff_depth := ctx.budget.depth if ctx.budget.depth > 0 else u32(tape.DEFAULT_DEPTH)
	if ctx.base_depth > eff_depth {
		return {}, tape.Exceeded{kind = .Depth, at = range.lo}
	}
	avail := max(u32(1), eff_depth - ctx.base_depth)
	sub := src[range.lo:range.hi]
	buf, aerr := make([]u8, 2 + len(sub), allocator)
	if aerr != nil {
		return {}, aerr
	}
	defer delete(buf, allocator)
	buf[0] = 'v'
	buf[1] = '='
	copy(buf[2:], sub)

	b := ctx.budget
	b.depth = avail + 1
	d := build(buf, spec, {budget = b}, allocator) or_return
	// `d.nodes`: `[0]=root Object, [1]=Key("v"), [2..]=value subtree`.
	sft, serr := edit.shift_fragment_tape(&d, range.lo, 2, 2, allocator)
	if serr != nil {
		return {}, serr
	}
	return sft, nil
}

@(private = "file")
toml_spec_of :: #force_inline proc "contextless" (f: ^tape.Format) -> (Spec, bool) {
	if f != nil && f.id >= ID && f.id <= ID + tape.Format_Id(max(Spec)) {
		return Spec(f.id - ID), true
	}
	return .Toml_1_0, false
}

@(private = "file")
resolve_edit_spec :: proc "contextless" (ov: ^Overlay, spec: Maybe(Spec), opts: Edit_Options) -> (Spec, Edit_Error) {
	if s, ok := spec.?; ok && s > max(Spec) {
		return .Toml_1_0, tape.Bad_Option{"spec"}
	}
	if opts.target != nil {
		s, ok := toml_spec_of(opts.target)
		if !ok {
			return .Toml_1_0, tape.Bad_Option{"target"}
		}
		return s, nil
	}
	if s, ok := spec.?; ok {
		return s, nil
	}
	if ov != nil && ov.base != nil {
		if s, ok := toml_spec_of(ov.base.format); ok {
			return s, nil
		}
	}
	return .Toml_1_1, nil
}

@(private = "file")
toml_walk_fragment_cb :: proc(data: rawptr, src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, allocator: runtime.Allocator) -> (edit.Fragment_Tape, tape.Error) {
	sb := (^Toml_Spec_Budget)(data)^
	return walk_fragment(src, range, ctx, sb.spec, allocator)
}

@(private = "file")
toml_full_build_cb :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	sb := (^Toml_Spec_Budget)(data)^
	return build(src, sb.spec, {budget = sb.budget}, allocator)
}

@(private)
toml_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Section_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private)
toml_spell_key :: proc(key: string, out: ^[dynamic]u8) -> edit.Error {
	if !utf8.valid_string(key) {
		return edit.refuse(.Bad_Name, "TOML key must be valid UTF-8")
	}
	if is_bare_key(key) {
		append(out, key) or_return
		return nil
	}
	edit.append_quoted_escaped(out, key, '"', escape_del = true) or_return
	return nil
}

// Reuses `toml.write` via `edit.materialize_subtree` for full-document reflow without mutating `ov`.
@(private)
toml_spell_document :: proc(spec: Spec, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> edit.Error {
	tmp_doc := edit.materialize_subtree(ov, ov.root, tape.ROOT, {flags = {.Include_Root_Comments}}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)

	encoded, _, werr := write(&tmp_doc, spec, {}, scratch)
	if werr != nil {
		return toml_write_err(werr)
	}
	defer delete(encoded, scratch)
	append(out, ..encoded) or_return
	return nil
}

@(private = "file")
edit_node_string :: proc(ov: ^Overlay, n: ^edit.Edit_Node, base_node: tape.Node_Index, scratch: runtime.Allocator) -> (txt: string, tmp: edit.Tmp_Text, err: runtime.Allocator_Error) {
	if n != nil && n.state == .Replaced && n.val.kind == .String {
		return n.val.text, {}, nil
	}
	bn := n.base if (n != nil && n.base != tape.NO_NODE) else base_node
	if bn != tape.NO_NODE {
		tmp = edit.decode_node_text_tmp(ov.base, bn, scratch) or_return
		return tmp.text, tmp, nil
	}
	return "", {}, nil
}

// Reuses `toml.write` via `edit.materialize_subtree` wrapped in `v = <val>` for scalars, arrays, and
// inline tables. Accepts either an overlay handle `h` or an untouched `base_node` so callers never
// need to mutate `ov` during commit.
@(private)
toml_spell_value :: proc(
	spec: Spec,
	ov: ^Overlay,
	h: Handle,
	out: ^[dynamic]u8,
	style: tape.Style,
	tag: string,
	scratch: runtime.Allocator,
	base_node := tape.NO_NODE,
) -> edit.Error {
	n: ^edit.Edit_Node
	kind: tape.Kind
	ref_base := base_node
	if h != edit.NO_HANDLE {
		ok: bool
		n, ok = edit.get_node(ov, h)
		if !ok {
			return edit.refuse(.Bad_Handle, "invalid handle in toml_spell_value")
		}
		if n.state == .Replaced && n.val.kind == .Raw {
			append(out, n.val.text) or_return
			return nil
		}
		kind = edit.node_kind(ov, h)
		ref_base = n.base
	} else if base_node != tape.NO_NODE && u64(base_node) < u64(len(ov.base.nodes)) {
		kind = ov.base.nodes[base_node].kind
	} else {
		return edit.refuse(.Bad_Handle, "invalid handle in toml_spell_value")
	}

	if kind == .Null {
		return edit.refuse(.Unspellable_Value, "TOML has no null value", ref_base)
	}

	// Explicit datetime `.Tag`: validate tag name and value directly with `datetime_starts` + `scan_datetime`, then emit unquoted.
	if len(tag) > 0 {
		want := tag_date_kind(tag)
		if want == .None {
			return edit.refuse(.Fact_No_Place, "unknown TOML datetime tag", ref_base)
		}
		txt, tmp_tk := edit_node_string(ov, n, base_node, scratch) or_return
		defer edit.free_tmp_text(tmp_tk, scratch)
		b := transmute([]u8)txt
		if !datetime_starts(b, 0) {
			return edit.refuse(.Fact_No_Place, "invalid TOML date-time value", ref_base)
		}
		end, got, v := scan_datetime(b, 0, spec == .Toml_1_1)
		if v != 0 || end != len(b) || got != want {
			return edit.refuse(.Fact_No_Place, "the text is not a TOML datetime of the type its tag names", ref_base)
		}
		append(out, txt) or_return
		return nil
	}

	// Validate explicit `.Style` overrides against the target node's kind and value.
	if style != .None {
		#partial switch style {
		case .Single, .Double, .Multiline_Double, .Multiline_Single, .Literal, .Folded:
			if kind != .String {
				return edit.refuse(.Fact_No_Place, "a quoting style applies only to a string", ref_base)
			}
		case .Hex, .Octal, .Binary:
			if kind != .Number {
				return edit.refuse(.Fact_No_Place, "a base style applies only to a non-negative integer", ref_base)
			}
			valid_base_int := false
			if n != nil && n.state == .Replaced {
				#partial switch n.val.kind {
				case .Int:  valid_base_int = n.val.i >= 0
				case .Uint: valid_base_int = n.val.u <= u64(max(i64))
				}
			} else if ref_base != tape.NO_NODE {
				if num, nok := tape.node_number(ov.base, ref_base); nok {
					valid_base_int = (num.kind == .Int && i64(num.bits) >= 0) || (num.kind == .Uint && num.bits <= u64(max(i64)))
				}
			}
			if !valid_base_int {
				return edit.refuse(.Fact_No_Place, "a base style applies only to a non-negative integer", ref_base)
			}
		case .Block, .Flow, .Dotted, .Implicit:
			if kind != .Object && kind != .Array {
				return edit.refuse(.Fact_No_Place, "a container style applies only to a table or array", ref_base)
			}
		}
	}

	// Direct scalar fast path for replaced scalars with no style override (avoids `materialize_subtree` + `toml.write`).
	if style == .None && n != nil && n.state == .Replaced {
		nbuf: [64]u8 = ---
		#partial switch n.val.kind {
		case .True:
			append(out, "true") or_return
			return nil
		case .False:
			append(out, "false") or_return
			return nil
		case .Int:
			ln := spell.put_i64(&nbuf[0], n.val.i)
			append(out, ..nbuf[:ln]) or_return
			return nil
		case .Uint:
			if n.val.u > u64(max(i64)) {
				return edit.refuse(.Unspellable_Value, "TOML integer exceeds max(i64)", ref_base)
			}
			ln := spell.put_u64(&nbuf[0], n.val.u)
			append(out, ..nbuf[:ln]) or_return
			return nil
		case .Float:
			if fn, ok := spell.put_f64(&nbuf[0], n.val.f); ok {
				append(out, ..nbuf[:fn]) or_return
				return nil
			}
			if math.is_nan(n.val.f) {
				append(out, "nan") or_return
			} else if n.val.f > 0 {
				append(out, "inf") or_return
			} else {
				append(out, "-inf") or_return
			}
			return nil
		case .String:
			if _, ok := kernel.utf8_valid_fast(transmute([]u8)n.val.text); !ok {
				return edit.refuse(.Unspellable_Value, "TOML string must be valid UTF-8", ref_base)
			}
			spell_basic_out(nil, out, n.val.text, false, false, false) or_return
			return nil
		}
	}

	// Explicit string style overrides (`.Single`, `.Multiline_Double`, `.Multiline_Single`).
	if style != .None && kind == .String {
		txt, tmp_tk := edit_node_string(ov, n, base_node, scratch) or_return
		defer edit.free_tmp_text(tmp_tk, scratch)
		if !utf8.valid_string(txt) {
			return edit.refuse(.Unspellable_Value, "TOML string must be valid UTF-8", ref_base)
		}
		#partial switch style {
		case .Single:
			if is_literal(txt, false) {
				append(out, '\'') or_return
				append(out, txt) or_return
				append(out, '\'') or_return
				return nil
			}
		case .Multiline_Single:
			if is_literal(txt, true) && (len(txt) == 0 || txt[len(txt) - 1] != '\'') {
				append(out, "'''\n") or_return
				append(out, txt) or_return
				append(out, "'''") or_return
				return nil
			}
		case .Multiline_Double:
			spell_basic_out(nil, out, txt, true, false, false) or_return
			return nil
		}
	}

	// Materialize as a 1-member wrapper `{v: val}` with `.Flow` on objects so `toml.write` writes `v = <inline_val>\n`.
	mat_style := tape.Style.Flow if kind == .Object else .None
	tmp_doc := edit.materialize_subtree(ov, h, base_node, {
		wrap_key   = "v",
		root_style = mat_style,
	}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)

	// Validate UTF-8 on strings before calling `toml.write` (which replaces invalid bytes with U+FFFD).
	for nd in tmp_doc.nodes {
		if nd.kind == .String && !utf8.valid_string(string(tape.span_bytes(&tmp_doc, nd.lo, nd.n))) {
			return edit.refuse(.Unspellable_Value, "TOML string must be valid UTF-8", ref_base)
		}
	}

	encoded, _, werr := write(&tmp_doc, spec, {}, scratch)
	if werr != nil {
		return toml_write_err(werr)
	}
	defer delete(encoded, scratch)

	// Strip `v = ` prefix and trailing `\n`.
	val_bytes := encoded
	if len(val_bytes) >= 4 && string(val_bytes[:4]) == "v = " {
		val_bytes = val_bytes[4:]
	}
	if len(val_bytes) > 0 && val_bytes[len(val_bytes) - 1] == '\n' {
		val_bytes = val_bytes[:len(val_bytes) - 1]
	}
	append(out, ..val_bytes) or_return
	return nil
}

@(private = "file")
toml_write_err :: proc "contextless" (err: Write_Error) -> edit.Error {
	#partial switch e in err {
	case runtime.Allocator_Error:
		return e
	case ops_write.Refused:
		return edit.refuse(.Unspellable_Value, "value cannot be spelled in TOML", e.node)
	case tape.Bad_Option:
		return e
	case:
		return edit.refuse(.Unspellable_Value, "TOML write failed")
	}
}
