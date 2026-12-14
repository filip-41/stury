package edit

import "core:bytes"
import "stury:lib/base/spell"
import "stury:lib/core/docbuf"
import "stury:lib/core/tape"

// Fact emission and scalar float formatting for `materialize_subtree`.

// Generic rodata `tape.Format` attached to materialized documents when no format-specific `target_format` is passed.
@(private, rodata)
MATERIALIZED_FORMAT := tape.Format {
	name      = "materialized",
	facts     = tape.COMMENTS + MAT_TEXT_FACTS + {.Tag, .Tag_Number, .Style, .Attribute, .Namespace, .Template_Syntax},
	dups      = .All,
	number    = docbuf.extended_number,
	same_text = docbuf.plain_same_text,
	key_hash  = docbuf.plain_key_hash,
}

// The fact kinds past comments a materialized document keeps as their text.
@(private = "file")
MAT_TEXT_FACTS :: tape.Facts{.Anchor, .Alias, .Instruction, .Instruction_Foot, .Doctype, .Directive, .Formula, .Link}

@(private)
format_mat_float :: proc "contextless" (f: f64, buf: ^[64]u8) -> string {
	if n, ok := spell.put_f64(&buf[0], f); ok {
		return string(buf[:n])
	}
	bits := transmute(u64)f
	if (bits & 0x000F_FFFF_FFFF_FFFF) != 0 {
		return "NaN"
	}
	return "-Infinity" if (bits >> 63) != 0 else "Infinity"
}

// Appends attribute `name="value"` with its value as decoded text, which a materialized document reads as its bytes.
@(private = "file")
mat_append_attr :: proc(cx: ^Mat_Cx, out_node: tape.Node_Index, name: string, val: []u8) -> Error {
	ok := docbuf.append_attribute(&cx.buf, out_node, name, val) or_return
	if !ok {
		return refuse(.Bad_Name, "attribute name too long")
	}
	return nil
}

@(private)
mat_emit_facts :: proc(cx: ^Mat_Cx, n: ^Edit_Node, has_n: bool, bn, out_node: tape.Node_Index, extra_style: tape.Style, is_root_val, replaced_val: bool) -> Error {
	opts, base := cx.opts, cx.ov.base
	allow_comment :: proc "contextless" (kind: tape.Fact_Kind, flags: Materialize_Flags, is_root: bool) -> bool {
		return !is_root || .Include_Root_Comments in flags || (.Include_Root_Foot in flags && kind == .Comment_Foot)
	}

	override_kinds: tape.Facts
	if has_n {
		for fo in n.facts {
			override_kinds += {fo.kind}
		}
	}

	emitted_tag := false

	if bn != tape.NO_NODE && uint(bn) < uint(len(base.nodes)) {
		if len(base.facts) > 0 {
			for bf in tape.facts_of(base, bn) {
				if bf.kind == .Style {
					continue
				}
				if bf.kind in override_kinds {
					if bf.kind != .Attribute {
						continue
					}
					overridden := false
					if .Name_Decodes not_in bf.marks {
						aname := string(tape.span_bytes(base, bf.lo, u32(bf.spelling)))
						for fo in n.facts {
							if fo.kind == .Attribute && fo.attr == aname {
								overridden = true
								break
							}
						}
					} else {
						kt, _ := tape.attribute(base, bf)
						aname := mat_decode_token(cx, base, kt) or_return
						for fo in n.facts {
							if fo.kind == .Attribute && fo.attr == aname {
								overridden = true
								break
							}
						}
					}
					if overridden {
						continue
					}
				}
				if bf.kind == .Tag && !replaced_val && !(is_root_val && .Skip_Root_Tags in opts.flags) {
					docbuf.append_fact(&cx.buf, out_node, .Tag, tape.span_bytes(base, bf.lo, bf.n)) or_return
					emitted_tag = true
				} else if bf.kind == .Tag_Number && !replaced_val && !(is_root_val && .Skip_Root_Tags in opts.flags) {
					if num, ok := tape.fact_number(base, bf); ok {
						docbuf.append_tag_number(&cx.buf, out_node, num) or_return
					}
				} else if bf.kind == .Attribute && .Attributes in opts.flags && !(is_root_val && .Skip_Root_Attributes in opts.flags) {
					if .Decodes not_in bf.marks && .Name_Decodes not_in bf.marks {
						// A name and value read as their bytes keep their fact's span as written.
						docbuf.append_fact(&cx.buf, out_node, .Attribute, tape.span_bytes(base, bf.lo, bf.n), bf.spelling) or_return
						continue
					}
					kt, vt := tape.attribute(base, bf)
					tk := decode_token_text_tmp(base, vt, cx.allocator) or_return
					defer free_tmp_text(tk, cx.allocator)
					akt := decode_token_text_tmp(base, kt, cx.allocator) or_return
					defer free_tmp_text(akt, cx.allocator)
					mat_append_attr(cx, out_node, akt.text, transmute([]u8)tk.text) or_return
				} else if bf.kind == .Namespace {
					append(&cx.facts, tape.Fact{node = out_node, lo = u64(len(cx.src)), kind = .Namespace, spelling = bf.spelling}) or_return
					cx.present += {.Namespace}
				} else if bf.kind in tape.COMMENTS && allow_comment(bf.kind, opts.flags, is_root_val) {
					docbuf.append_fact(&cx.buf, out_node, bf.kind, tape.fact_body(base, bf)) or_return
				} else if bf.kind in MAT_TEXT_FACTS && !(replaced_val && bf.kind in (tape.Facts{.Anchor, .Alias})) {
					// Leading XML misc facts belong outside a synthetic `<_>` wrapper, not inside its content;
					// root directives (`---`, `...`, `%YAML`) stay outside an in-place root value splice.
					if is_root_val && len(opts.wrap_key) > 0 && bf.kind in (tape.Facts{.Instruction, .Doctype, .Directive}) {
						continue
					}
					if is_root_val && .Skip_Root_Directives in opts.flags && bf.kind == .Directive {
						continue
					}
					if bf.kind in (tape.Facts{.Instruction, .Instruction_Foot, .Doctype, .Directive}) {
						docbuf.append_fact(&cx.buf, out_node, bf.kind, tape.span_bytes(base, bf.lo, bf.n), bf.spelling) or_return
					} else {
						docbuf.append_fact(&cx.buf, out_node, bf.kind, tape.fact_body(base, bf)) or_return
					}
				}
			}
		}

		if .Style not_in override_kinds && extra_style == .None && (.Styles in base.flags || .Style in base.present) {
			if st := tape.style(base, bn); st != .None && (!replaced_val || (has_n && style_compatible(st, n.val, base.nodes[bn].kind))) {
				docbuf.append_style(&cx.buf, out_node, st) or_return
			}
		}
		if .Template_Syntax not_in override_kinds && tape.template_syntax(base, bn) && ((!replaced_val && base.nodes[bn].kind == .String) || (replaced_val && (has_n && n.val.kind == .String))) {
			append(&cx.facts, tape.Fact{node = out_node, kind = .Template_Syntax, value_at = 1}) or_return
			cx.present += {.Template_Syntax}
		}
		if !emitted_tag && .Tag not_in override_kinds && !(is_root_val && .Skip_Root_Tags in opts.flags) {
			if date := tape.date_kind(base, bn); date != .None {
				if !replaced_val {
					docbuf.append_fact(&cx.buf, out_node, .Tag, transmute([]u8)tape.DATE_NAMES[date]) or_return
				} else if has_n && n.val.kind == .String && .Style not_in override_kinds && extra_style == .None {
					if dk := spell.classify_toml_datetime(n.val.text, optional_seconds = true); dk != .None {
						docbuf.append_fact(&cx.buf, out_node, .Tag, transmute([]u8)tape.DATE_NAMES[tape.Date_Kind(dk)]) or_return
					}
				}
			}
		}
	}

	if has_n {
		for fo in n.facts {
			if fo.deleted {
				continue
			}
			#partial switch fo.kind {
			case .Tag:
				if is_root_val && .Skip_Root_Tags in opts.flags {
					continue
				}
				if len(fo.values) > 0 {
					docbuf.append_fact(&cx.buf, out_node, .Tag, transmute([]u8)fo.values[0]) or_return
				}
			case .Tag_Number:
				if !(is_root_val && .Skip_Root_Tags in opts.flags) {
					docbuf.append_tag_number(&cx.buf, out_node, {bits = u64(fo.number), kind = .Int}) or_return
				}
			case .Attribute:
				if .Attributes in opts.flags && !(is_root_val && .Skip_Root_Attributes in opts.flags) && len(fo.values) > 0 {
					mat_append_attr(cx, out_node, fo.attr, transmute([]u8)fo.values[0]) or_return
				}
			case .Comment, .Comment_Inline, .Comment_Foot:
				if !allow_comment(fo.kind, opts.flags, is_root_val) {
					continue
				}
				for line in fo.values {
					flo, pad := u64(len(cx.src)), fo.padded && len(line) > 0
					if pad && line[0] != ' ' && line[0] != '\t' {
						append(&cx.src, ' ') or_return
					}
					append(&cx.src, line) or_return
					// Block-delimited comments (`<!-- ... -->` in markup, `/* ... */` for multiline comments when
					// targeting generic `MATERIALIZED_FORMAT`) need a trailing space before the closing delimiter;
					// single-line `#` / `//` comments must not carry trailing spaces.
					if pad && line[len(line) - 1] != ' ' && line[len(line) - 1] != '\t' {
						has_nl := .Attributes not_in opts.flags && (bytes.index_byte(transmute([]u8)line, '\n') >= 0 || bytes.index_byte(transmute([]u8)line, '\r') >= 0)
						if .Attributes in opts.flags || (opts.target_format == nil && has_nl) {
							append(&cx.src, ' ') or_return
						}
					}
					append(&cx.facts, tape.Fact{node = out_node, lo = flo, n = u32(u64(len(cx.src)) - flo), kind = fo.kind}) or_return
					cx.present += {fo.kind}
				}
			case .Anchor, .Alias, .Instruction, .Instruction_Foot, .Doctype, .Directive, .Formula, .Link:
				if len(fo.values) > 0 {
					docbuf.append_fact(&cx.buf, out_node, fo.kind, transmute([]u8)fo.values[0]) or_return
				}
			case .Template_Syntax:
				tgt_is_str := (has_n && replaced_val && n.val.kind == .String) || (!replaced_val && bn != tape.NO_NODE && uint(bn) < uint(len(base.nodes)) && base.nodes[bn].kind == .String)
				if tgt_is_str && len(fo.values) > 0 && fo.values[0] == "true" {
					append(&cx.facts, tape.Fact{node = out_node, kind = .Template_Syntax, value_at = 1}) or_return
					cx.present += {.Template_Syntax}
				}
			case .Style:
				if fo.style != .None && extra_style == .None {
					docbuf.append_style(&cx.buf, out_node, fo.style) or_return
				}
			}
		}
	}
	if extra_style != .None {
		docbuf.append_style(&cx.buf, out_node, extra_style) or_return
	}
	return nil
}
