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

edit_init :: edit.init
edit_destroy :: edit.destroy

// Commits overlay edits into byte-preserving JSON, JSONC, or JSON5 text in `allocator`.
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (
	res: edit.Commit_Result,
	err: edit.Error,
) {
	resolved := edit.resolve_spec(ov, spec, opts, tape.FORMAT_ID_JSON) or_return
	return commit_json(ov, resolved, opts, allocator)
}

// Commits overlay edits and splices the changed fragments into a new `tape.Document` in `allocator`.
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (
	doc: tape.Document,
	res: edit.Commit_Result,
	err: edit.Error,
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
	cx: ^Json_Compose_Cx,
	h: edit.Handle,
	out: ^[dynamic]u8,
	indent: string,
	unit: string,
	eol: string,
	style: tape.Style,
) -> edit.Error {
	ov, spec, alloc := cx.ov, cx.spec, cx.allocator
	if n, ok := edit.get_node(ov, h); ok {
		if n.state == .Replaced && n.val.kind == .Raw {
			if verr := validate(transmute([]u8)n.val.text, spec, {budget = cx.opts.budget}, alloc); verr != nil {
				return edit.convert_tape_error(verr)
			}
			append(out, n.val.text) or_return
			return nil
		}
		if n.state == .Replaced && n.val.kind == .Base_Ref && uint(n.val.base_ref) < uint(len(ov.base.nodes)) && len(n.facts) == 0 {
			bn := ov.base.nodes[n.val.base_ref]
			bf := ov.base.format
			same_compat := bf != nil && bn.role == .Value && bn.spelling & tape.SPELLING_LAX == 0 &&
				(bf.id == tape.FORMAT_ID_JSON || bf == as(spec) || (bf.id == FORMATS[.Jsonc].id && bn.kind < .Array))
			if same_compat {
				if blo, bhi, bok := edit.node_byte_span(ov.base, n.val.base_ref); bok && bhi <= u64(len(ov.base.src)) {
					if raw := ov.base.src[blo:bhi]; kernel.index_byte(raw, '\n') < 0 {
						append(out, ..raw) or_return
						return nil
					}
				}
			}
		}
		if spec == .Json5 && style != .None {
			if style == .Single {
				if n.state == .Replaced && n.val.kind == .String {
					spell.append_quoted_escaped(out, n.val.text, '\'') or_return
					return nil
				}
				if n.base != tape.NO_NODE && (ov.base.nodes[n.base].kind == .String || ov.base.nodes[n.base].kind == .Plain) {
					tk := edit.decode_node_text_tmp(ov.base, n.base, alloc) or_return
					defer edit.free_tmp_text(tk, alloc)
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
				spell.append_quoted_escaped(out, n.val.text, '"') or_return
				return nil
			}
		}
	}

	tmp_doc := edit.materialize_subtree(ov, h, tape.NO_NODE, {
		flags = {.Dedup_Keys, .Include_Root_Foot} if spec != .Json else {.Dedup_Keys},
	}, alloc) or_return
	defer tape.destroy_document(&tmp_doc)
	orig_facts := tmp_doc.facts
	defer tmp_doc.facts = orig_facts

	// Root foot comments at or after `ov.base.root_close` sit outside the spliced `[c_lo, c_hi]`
	// root container span and stay untouched in `ov.base.src`; exclude them from `tmp_doc` so
	// `json.write` does not also emit them inside the closing brace during reflow or replacement.
	if spec != .Json && len(tmp_doc.facts) > 0 && ov.base.root_close > 0 {
		if rn, rok := edit.get_node(ov, h); rok && rn.base == tape.ROOT {
			has_foot_override := false
			for fo in rn.facts {
				if fo.kind == .Comment_Foot {
					has_foot_override = true
					break
				}
			}
			if !has_foot_override {
				base_facts := tape.facts_of(ov.base, tape.ROOT)
				bf_i := 0
				w := 0
				for f in tmp_doc.facts {
					if f.node == tape.ROOT && f.kind == .Comment_Foot {
						for bf_i < len(base_facts) && base_facts[bf_i].kind != .Comment_Foot {
							bf_i += 1
						}
						is_after_root := bf_i < len(base_facts) && base_facts[bf_i].lo >= ov.base.root_close
						if bf_i < len(base_facts) {
							bf_i += 1
						}
						if is_after_root {
							continue
						}
					}
					tmp_doc.facts[w] = f
					w += 1
				}
				tmp_doc.facts = tmp_doc.facts[:w]
			}
		}
	}

	wopts: Write_Options
	if len(unit) > 0 {
		if unit[0] == '\t' {
			wopts.tab = true
		} else {
			wopts.indent = u8(min(len(unit), 255))
		}
	}
	encoded, wdrop, werr := write(&tmp_doc, spec, wopts, alloc)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in target JSON spec", "JSON write failed")
	}
	cx.dropped += wdrop
	defer delete(encoded, alloc)

	// Re-indent continuation lines by `indent` and normalize line endings to `eff_eol` (shifts lines inside block comments).
	eff_eol := eol if len(eol) > 0 else "\n"
	edit.append_reflow_lines(out, encoded, eff_eol, transmute([]u8)indent) or_return
	return nil
}
