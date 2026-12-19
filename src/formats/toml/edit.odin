package toml

import "base:runtime"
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
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Toml_1_1) or_return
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
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Toml_1_1) or_return
	res = commit_section(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}, wrap_prefix = "v=", strip_nodes = 2) or_return
	return doc, res, nil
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
	spell_basic_out(nil, out, key, false, false, false) or_return
	return nil
}

// Reuses `toml.write` via `edit.materialize_subtree` for full-document reflow without mutating `ov`.
@(private)
toml_spell_document :: proc(spec: Spec, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> edit.Error {
	tmp_doc := edit.materialize_subtree(ov, ov.root, tape.ROOT, {flags = {.Include_Root_Comments}}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)

	encoded, _, werr := write(&tmp_doc, spec, {}, scratch)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in TOML", "TOML write failed")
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

@(private)
validate_toml_raw_value :: proc(raw: string, spec: Spec, budget: tape.Budget, scratch: runtime.Allocator, base_node := tape.NO_NODE) -> edit.Error {
	wrapped, aerr := make([]u8, 4 + len(raw), scratch)
	if aerr != nil {
		return aerr
	}
	defer delete(wrapped, scratch)
	wrapped[0], wrapped[1], wrapped[2], wrapped[3] = 'v', ' ', '=', ' '
	copy(wrapped[4:], raw)
	doc, berr := build(wrapped, spec, {budget = budget}, scratch)
	if berr != nil {
		return edit.convert_tape_error(berr)
	}
	defer tape.destroy_document(&doc)
	if len(doc.nodes) == 0 || doc.nodes[0].kind != .Object {
		return edit.refuse(.Unspellable_Value, "raw TOML fragment must be a single value", base_node)
	}
	r := tape.Reader{doc = &doc}
	ch, _, cerr := tape.children(r, tape.ROOT, scratch, .All)
	if cerr != nil {
		return cerr
	}
	defer tape.destroy_children(&ch)
	count := 0
	for {
		_, _, p := tape.next_child(r, &ch, .All)
		if p != .Found {
			break
		}
		count += 1
	}
	if count != 1 {
		return edit.refuse(.Unspellable_Value, "raw TOML fragment must be a single value", base_node)
	}
	return nil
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
	tag_deleted := false,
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
			validate_toml_raw_value(n.val.text, spec, {}, scratch, ref_base) or_return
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

	eff_style := style if style != .None else edit.inherited_style(ov, n)

	// Fast path for replaced scalars, preserving style without materializing a temporary document.
	if n != nil && n.state == .Replaced {
		nbuf: [72]u8 = ---
		#partial switch n.val.kind {
		case .True:
			append(out, "true") or_return
			return nil
		case .False:
			append(out, "false") or_return
			return nil
		case .Int, .Uint:
			if n.val.kind == .Uint && n.val.u > u64(max(i64)) {
				return edit.refuse(.Unspellable_Value, "TOML integer exceeds max(i64)", ref_base)
			}
			// jq normalizes integral floats (`2.0` -> `2`, `2.5e3` -> `2500`), so an integer-valued
			// replacement onto an existing float node keeps the node a float when exact in f64 and
			// not explicitly styled in a non-decimal integer radix.
			i := n.val.i if n.val.kind == .Int else i64(n.val.u)
			if ref_base != tape.NO_NODE && eff_style != .Hex && eff_style != .Octal && eff_style != .Binary && i <= (1 << 53) && i >= -(1 << 53) {
				if num, ok := tape.node_number(ov.base, ref_base); ok && num.kind == .Float {
					if fn, fok := spell.put_f64(&nbuf[0], f64(i)); fok {
						append(out, ..nbuf[:fn]) or_return
						return nil
					}
				}
			}
			hex_upper := false
			if eff_style == .Hex {
				_, hex_upper = edit.base_hex_case(ov.base, n.base)
			}
			if wrote := edit.append_radix_int(out, n.val, eff_style, hex_upper = hex_upper) or_return; wrote {
				return nil
			}
			ln := spell.put_i64(&nbuf[0], n.val.i) if n.val.kind == .Int else spell.put_u64(&nbuf[0], n.val.u)
			append(out, ..nbuf[:ln]) or_return
			return nil
		case .Float:
			if fn, ok := spell.put_f64(&nbuf[0], n.val.f); ok {
				append(out, ..nbuf[:fn]) or_return
				has_dot_or_exp := false
				for ch in nbuf[:fn] {
					if ch == '.' || ch == 'e' || ch == 'E' { has_dot_or_exp = true; break }
				}
				if !has_dot_or_exp { append(out, ".0") or_return }
				return nil
			}
			append(out, "nan" if n.val.f != n.val.f else ("inf" if n.val.f > 0 else "-inf")) or_return
			return nil
		case .String:
			if !kernel.utf8_valid(transmute([]u8)n.val.text) {
				return edit.refuse(.Unspellable_Value, "TOML string must be valid UTF-8", ref_base)
			}
			// Preserve native unquoted TOML datetime literal when updating an existing TOML date/time node
			// with a valid TOML date/time string, unless `.@tag` was explicitly deleted or a quoting style was requested.
			if style == .None && !tag_deleted && n.base != tape.NO_NODE && tape.date_kind(ov.base, n.base) != .None {
				b := transmute([]u8)n.val.text
				if datetime_starts(b, 0) {
					if end, _, v := scan_datetime(b, 0, spec == .Toml_1_1); v == 0 && end == len(b) {
						append(out, n.val.text) or_return
						return nil
					}
				}
			}
			if wrote := spell_toml_styled_string(out, n.val.text, eff_style, true) or_return; wrote {
				return nil
			}
			spell_basic_out(nil, out, n.val.text, false, false, false) or_return
			return nil
		}
	}

	if style != .None && kind == .String {
		txt, tmp_tk := edit_node_string(ov, n, base_node, scratch) or_return
		defer edit.free_tmp_text(tmp_tk, scratch)
		if !utf8.valid_string(txt) {
			return edit.refuse(.Unspellable_Value, "TOML string must be valid UTF-8", ref_base)
		}
		if wrote := spell_toml_styled_string(out, txt, style, false) or_return; wrote {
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
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in TOML", "TOML write failed")
	}
	defer delete(encoded, scratch)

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

@(private = "file", require_results)
spell_toml_styled_string :: proc(out: ^[dynamic]u8, txt: string, style: tape.Style, allow_yaml_block: bool) -> (wrote: bool, err: runtime.Allocator_Error) {
	#partial switch style {
	case .Single:
		if is_literal(txt, false) {
			append(out, '\'') or_return
			append(out, txt) or_return
			append(out, '\'') or_return
			return true, nil
		}
	case .Multiline_Single, .Literal, .Folded:
		if style != .Multiline_Single && !allow_yaml_block {
			return false, nil
		}
		if is_literal(txt, true) && (len(txt) == 0 || txt[len(txt) - 1] != '\'') {
			append(out, "'''\n") or_return
			append(out, txt) or_return
			append(out, "'''") or_return
			return true, nil
		}
		if allow_yaml_block {
			spell_basic_out(nil, out, txt, true, false, false) or_return
			return true, nil
		}
	case .Multiline_Double:
		spell_basic_out(nil, out, txt, true, false, false) or_return
		return true, nil
	}
	return false, nil
}
