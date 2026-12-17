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

// Commits overlay edits into byte-preserving JSON, JSONC, or JSON5 text in `allocator`.
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	res: Commit_Result,
	err: Edit_Error,
) {
	resolved := edit.resolve_spec(ov, spec, opts, tape.FORMAT_ID_JSON) or_return
	return commit_json(ov, resolved, opts, allocator)
}

// Commits overlay edits and splices the changed fragments into a new `tape.Document` in `allocator`.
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
	resolved := edit.resolve_spec(ov, spec, opts, tape.FORMAT_ID_JSON) or_return
	res = commit_json(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}) or_return
	return doc, res, nil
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
	spell.append_quoted_escaped(out, key, '\'' if spec == .Json5 && quote == '\'' else '"') or_return
	return nil
}

@(private = "file")
json5_ident :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if len(s) == 0 || IDENT[s[0]] != IDENT_START {
		return false
	}
	for c in (transmute([]u8)s)[1:] {
		if IDENT[c] == 0 {
			return false
		}
	}
	return true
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
			if verr := validate(transmute([]u8)n.val.text, spec, {}, ov.allocator); verr != nil {
				return edit.convert_tape_error(verr)
			}
			append(out, n.val.text) or_return
			return nil
		}
		if n.state == .Replaced && n.val.kind == .Base_Ref && n.val.base_ref != tape.NO_NODE && len(n.facts) == 0 {
			bf := ov.base.format
			same_compat := bf != nil && (bf.id == tape.FORMAT_ID_JSON || bf == as(spec) ||
				(bf.id == tape.FORMAT_ID_JSON + tape.Format_Id(Spec.Jsonc) && ov.base.nodes[n.val.base_ref].kind < .Array))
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
			case .Int, .Uint:
				if spec == .Json5 && style == .Hex {
					hex_prefix, hex_upper := edit.base_hex_case(ov.base, n.base)
					if wrote := edit.append_radix_int(out, n.val, .Hex, hex_prefix = hex_prefix, hex_upper = hex_upper) or_return; wrote {
						return nil
					}
				}
				buf: [24]u8 = ---
				nn := spell.put_i64(&buf[0], n.val.i) if n.val.kind == .Int else spell.put_u64(&buf[0], n.val.u)
				append(out, ..buf[:nn]) or_return
				return nil
			case .Float:
				buf: [32]u8 = ---
				if nn, fok := spell.put_f64(&buf[0], n.val.f); fok {
					append(out, ..buf[:nn]) or_return
					return nil
				}
			case .String:
				spell.append_quoted_escaped(out, n.val.text, '\'' if spec == .Json5 && style == .Single else '"') or_return
				return nil
			}
		}
		// JSON5 single-quoted string or hex integer override on a replaced (with non-style facts) or base scalar.
		if spec == .Json5 {
			if style == .Single {
				if n.state == .Replaced && n.val.kind == .String {
					spell.append_quoted_escaped(out, n.val.text, '\'') or_return
					return nil
				}
				if n.base != tape.NO_NODE && (ov.base.nodes[n.base].kind == .String || ov.base.nodes[n.base].kind == .Plain) {
					tk := edit.decode_node_text_tmp(ov.base, n.base, ov.allocator) or_return
					defer edit.free_tmp_text(tk, ov.allocator)
					spell.append_quoted_escaped(out, tk.text, '\'') or_return
					return nil
				}
			} else if style == .Hex {
				hex_prefix, hex_upper := edit.base_hex_case(ov.base, n.base)
				if n.state == .Replaced {
					if wrote := edit.append_radix_int(out, n.val, .Hex, hex_prefix = hex_prefix, hex_upper = hex_upper) or_return; wrote {
						return nil
					}
				} else if n.base != tape.NO_NODE && ov.base.nodes[n.base].kind == .Number {
					if num, nok := tape.node_number(ov.base, n.base); nok {
						ev := edit.val_int(i64(num.bits)) if num.kind == .Int else edit.Edit_Value{kind = .Uint, u = num.bits} if num.kind == .Uint else edit.Edit_Value{}
						if wrote := edit.append_radix_int(out, ev, .Hex, hex_prefix = hex_prefix, hex_upper = hex_upper) or_return; wrote {
							return nil
						}
					}
				}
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
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in target JSON spec", "JSON write failed")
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
