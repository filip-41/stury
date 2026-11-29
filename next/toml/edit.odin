package toml

import "base:runtime"
import "core:unicode/utf8"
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

edit_init :: proc(ov: ^Overlay, doc: ^tape.Document, allocator := context.allocator) -> Edit_Error {
	return edit.init(ov, doc, allocator)
}

edit_destroy :: proc(ov: ^Overlay) {
	edit.destroy(ov)
}

commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	res: Commit_Result,
	err: Edit_Error,
) {
	return commit_section(ov, resolve_edit_spec(ov, spec, opts), opts, allocator)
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
	resolved := resolve_edit_spec(ov, spec, opts)
	r := commit_section(ov, resolved, opts, allocator) or_return
	eff_opts := opts
	eff_opts.target = as(resolved)
	d, serr := edit.splice_document(ov.base, &r, eff_opts, toml_walk_fragment_cb, &resolved, toml_full_build_cb, &resolved, allocator)
	if serr != nil {
		edit.destroy_commit_result(&r)
		return {}, {}, serr
	}
	return d, r, nil
}

// Walks `src[range.lo:range.hi]` as a single TOML value via a 2-byte `v=` wrapper and shifts
// every node, fact, and count offset to match `range.lo`.
walk_fragment :: proc(
	src: []u8,
	range: edit.Byte_Range,
	ctx: edit.Fragment_Context,
	spec := Spec.Toml_1_0,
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

	d := build(buf, spec, {budget = {depth = avail + 1}}, allocator) or_return
	// `d.nodes`: `[0]=root Object, [1]=Key("v"), [2..]=value subtree`.
	sft, serr := edit.shift_fragment_tape(&d, range.lo, 2, 2, allocator)
	if serr != nil {
		return {}, serr
	}
	return sft, nil
}

@(private = "file")
resolve_edit_spec :: proc "contextless" (ov: ^Overlay, spec: Maybe(Spec), opts: Edit_Options) -> Spec {
	toml_spec_of :: #force_inline proc "contextless" (f: ^tape.Format) -> Spec {
		return .Toml_1_1 if (f != nil && f.id == ID + 1) else .Toml_1_0
	}
	if opts.target != nil {
		return toml_spec_of(opts.target)
	}
	if s, ok := spec.?; ok {
		return s
	}
	if ov != nil && ov.base != nil {
		return toml_spec_of(ov.base.format)
	}
	return .Toml_1_0
}

@(private = "file")
toml_walk_fragment_cb :: proc(data: rawptr, src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, allocator: runtime.Allocator) -> (edit.Fragment_Tape, tape.Error) {
	return walk_fragment(src, range, ctx, (^Spec)(data)^, allocator)
}

@(private = "file")
toml_full_build_cb :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	return build(src, (^Spec)(data)^, {}, allocator)
}

@(private)
toml_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	return validate(src, (^Spec)(data)^, {}, allocator)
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
	style: string,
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

	// Explicit datetime `.Tag`: validate tag name and value, then emit unquoted.
	if len(tag) > 0 {
		known_dt := tag == "datetime" || tag == "date-time" || tag == "date" || tag == "time" ||
			tag == "date-local" || tag == "time-local" || tag == "datetime-local" ||
			tag == "offset-date-time" || tag == "local-date-time" || tag == "local-date" || tag == "local-time"
		if !known_dt {
			return edit.refuse(.Fact_No_Place, "unknown TOML datetime tag", ref_base)
		}
		txt, tmp_tk := edit_node_string(ov, n, base_node, scratch) or_return
		defer edit.free_tmp_text(tmp_tk, scratch)
		chk := make([]u8, 4 + len(txt), scratch) or_return
		defer delete(chk, scratch)
		copy(chk[:4], "v = ")
		copy(chk[4:], txt)
		if validate(chk, spec, {}, scratch) != nil {
			return edit.refuse(.Fact_No_Place, "invalid TOML date-time value", ref_base)
		}
		append(out, txt) or_return
		return nil
	}

	// Explicit string style overrides (`"literal"`, `"multiline"`, `"multiline_literal"`).
	if len(style) > 0 && kind == .String {
		txt, tmp_tk := edit_node_string(ov, n, base_node, scratch) or_return
		defer edit.free_tmp_text(tmp_tk, scratch)
		if !utf8.valid_string(txt) {
			return edit.refuse(.Unspellable_Value, "TOML string must be valid UTF-8", ref_base)
		}
		switch style {
		case "literal":
			if is_literal(txt, false) {
				append(out, '\'') or_return
				append(out, txt) or_return
				append(out, '\'') or_return
				return nil
			}
		case "multiline_literal":
			if is_literal(txt, true) && (len(txt) == 0 || txt[len(txt) - 1] != '\'') {
				append(out, "'''\n") or_return
				append(out, txt) or_return
				append(out, "'''") or_return
				return nil
			}
		case "multiline":
			append(out, "\"\"\"\n") or_return
			toml_append_multiline_basic_body(out, txt) or_return
			append(out, "\"\"\"") or_return
			return nil
		}
	}

	// Materialize as a 1-member wrapper `{v: val}` with `style = "inline"` on objects so `toml.write` writes `v = <inline_val>\n`.
	mat_style := "inline" if kind == .Object else ""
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

// Spells the body of a TOML multiline basic string (`"""..."""`), escaping `"` whenever it would
// form 3+ consecutive quotes or sit at the end of the string (preventing collision with closing `"""`).
@(private = "file")
toml_append_multiline_basic_body :: proc(out: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	hex := "0123456789abcdef"
	b := transmute([]u8)s
	q_run := 0
	for c, i in b {
		if c == '"' {
			q_run += 1
			if q_run >= 3 || i + 1 == len(b) {
				append(out, `\"`) or_return
				q_run = 0
			} else {
				append(out, '"') or_return
			}
			continue
		}
		q_run = 0
		switch c {
		case '\\': append(out, `\\`) or_return
		case '\b': append(out, `\b`) or_return
		case '\f': append(out, `\f`) or_return
		case '\r': append(out, `\r`) or_return
		case '\n', '\t': append(out, c) or_return
		case:
			if c < 0x20 || c == 0x7F {
				append(out, `\u00`) or_return
				append(out, hex[c >> 4], hex[c & 0xF]) or_return
			} else {
				append(out, c) or_return
			}
		}
	}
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
