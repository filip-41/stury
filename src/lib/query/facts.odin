package query

import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Fact reading and path-step helpers: `.@comment`, `.@tag`, `.@anchor`, `.@alias`, `.@style`,
// `.@name`, `.@namespace`, `.@content`, `.@pi`, `.@doctype`, `.@directives`, `.@attrs`, and `.&attr`.
// In a path, a fact step is `{"fact": "<name>"}` or `{"fact": "attribute", "name": "<attr>"}` and must be last.

Fact_Class :: enum u8 {
	Comment,
	Property,
	Markup,
}

Fact_Info :: struct {
	name:      string,
	kind:      tape.Fact_Kind,
	read_only: bool,
	class:     Fact_Class,
}

// Fact catalogue; order determines the error-message listing.
@(rodata)
FACT_CATALOG := [?]Fact_Info {
	{"comment",        .Comment,        false, .Comment},
	{"comment_inline", .Comment_Inline, false, .Comment},
	{"comment_foot",   .Comment_Foot,   false, .Comment},
	{"tag",            .Tag,            false, .Property},
	{"anchor",         .Anchor,         false, .Property},
	{"alias",          .Alias,          false, .Property},
	{"template_syntax", .Template_Syntax, false, .Property},
	{"style",          .Style,          false, .Property},
	{"name",           .Name,           true,  .Property},
	{"namespace",      .Namespace,      true,  .Property},
	{"content",        .Content,        true,  .Property},
	{"pi",             .Instruction,    true,  .Markup},
	{"doctype",        .Doctype,        true,  .Markup},
	{"directives",     .Directive,      true,  .Markup},
	{"attrs",          .Attribute,      false, .Markup},
	{"formula",        .Formula,        false, .Property},
	{"merge",          .Merge,          true,  .Property},
	{"link",           .Link,           false, .Property},
}

FACT_LIST :: "comment, comment_inline, comment_foot, tag, anchor, alias, template_syntax, style, name, namespace, content, pi, doctype, directives, attrs, formula, merge, link, comment_head, head_comment, inline_comment, foot_comment"

@(private = "file")
catalog_kind :: proc "contextless" (name: string) -> (tape.Fact_Kind, bool) {
	for info in FACT_CATALOG {
		if info.name == name {
			return info.kind, true
		}
	}
	return .Comment, false
}

// Looks up `.@name` (without `@`) in the fact catalogue, including comment aliases.
fact_named :: proc "contextless" (name: string) -> (tape.Fact_Kind, bool) {
	if kind, ok := catalog_kind(name); ok {
		return kind, true
	}
	switch name {
	case "comment_head", "head_comment":
		return .Comment, true
	case "inline_comment":
		return .Comment_Inline, true
	case "foot_comment":
		return .Comment_Foot, true
	case "tag_number":
		return .Tag_Number, true
	}
	return .Comment, false
}

STYLE_LIST :: "plain, single, double, literal, folded, multiline-double, multiline-single, hex, octal, binary, block, flow, dotted, implicit"

// The style named `name` in `tape.STYLE_NAMES`.
style_named :: proc "contextless" (name: string) -> (tape.Style, bool) {
	for spelled, style in tape.STYLE_NAMES {
		if style != .None && spelled == name {
			return style, true
		}
	}
	return .None, false
}

// Catalogue info for `kind`.
fact_info :: proc "contextless" (kind: tape.Fact_Kind) -> (Fact_Info, bool) {
	for info in FACT_CATALOG {
		if info.kind == kind {
			return info, true
		}
	}
	if kind == .Tag_Number {
		return {"tag_number", .Tag_Number, false, .Property}, true
	}
	return {}, false
}

// Path-step name for `kind`.
fact_step_name :: proc "contextless" (kind: tape.Fact_Kind) -> string {
	if info, ok := fact_info(kind); ok {
		return info.name
	}
	return ""
}

// Builds the path step `{"fact": "<name>"}` for `kind`.
@(require_results)
fact_key :: proc(h: ^Heap, kind: tape.Fact_Kind) -> (res: Value, status: Status) {
	o := make_object(h, 1) or_return
	if s := object_put_fresh(h, &o, text_borrowed("fact"), text_borrowed(fact_step_name(kind))); s != .Ok {
		release(h, o)
		return NULL, s
	}
	return o, .Ok
}

// Builds the path step `{"fact": "attribute", "name": "<attr>"}` for `.&attr`.
@(require_results)
attribute_key :: proc(h: ^Heap, attr: string) -> (res: Value, status: Status) {
	o := make_object(h, 2) or_return
	defer if status != .Ok {
		release(h, o)
	}
	object_put_fresh(h, &o, text_borrowed("fact"), text_borrowed("attribute")) or_return
	name := text_value(h, attr) or_return
	object_put_fresh(h, &o, text_borrowed("name"), name) or_return
	return o, .Ok
}

// Classifies a compile-time literal `.Object` value as a fact step without touching a `Heap`.
@(private = "file")
classify_literal_fact :: proc "contextless" (key: Value) -> (kind: tape.Fact_Kind, is_attr, known, unknown: bool) {
	if key.kind != .Object {
		return
	}
	ob := (^Object_Block)(key.p)
	n := int(ob.len)
	if n < 1 || n > 2 {
		return
	}
	entries := object_entries(ob)
	fi := find_key(ob, "fact")
	if fi < 0 || entries[fi].value.kind != .String {
		return
	}
	fname := text_of(entries[fi].value)
	if n == 2 {
		if fname != "attribute" {
			return
		}
		ni := find_key(ob, "name")
		if ni >= 0 && entries[ni].value.kind == .String {
			return .Attribute, true, true, false
		}
		return
	}
	if fk, ok := fact_named(fname); ok {
		return fk, false, true, false
	}
	return .Comment, false, false, true
}

// Read-only `fact_step` for compile-time literal `.Object` values without touching a `Heap` (safe across threads on a
// shared immutable `Program`).
fact_step_literal :: proc "contextless" (key: Value) -> (kind: tape.Fact_Kind, is_attr: bool, ok: bool) {
	kind, is_attr, ok, _ = classify_literal_fact(key)
	return
}

// Read-only attribute name extractor for a compile-time literal `.Attribute` fact step `{"fact":"attribute","name":"..."}`.
fact_step_attr_literal :: proc "contextless" (key: Value) -> (name: string, ok: bool) {
	if key.kind != .Object { return "", false }
	ob := (^Object_Block)(key.p)
	if int(ob.len) != 2 { return "", false }
	entries := object_entries(ob)
	fi := find_key(ob, "fact")
	if fi < 0 || entries[fi].value.kind != .String || text_of(entries[fi].value) != "attribute" { return "", false }
	ni := find_key(ob, "name")
	if ni < 0 || entries[ni].value.kind != .String { return "", false }
	return text_of(entries[ni].value), true
}

// Read-only `unknown_fact_step` for compile-time literal `.Object` values without touching a `Heap`.
is_unknown_fact_step_literal :: proc "contextless" (key: Value) -> bool {
	_, _, _, unknown := classify_literal_fact(key)
	return unknown
}

// Whether `key` is a known fact path step (`{"fact": "<name>"}` or `{"fact": "attribute", "name": "<attr>"}`).
fact_step :: proc(h: ^Heap, key: Value) -> (kind: tape.Fact_Kind, is_attr: bool, ok: bool) {
	if type_of(key) != .Object {
		return
	}
	n := length_of(h, key)
	if n < 1 || n > 2 {
		return
	}
	fv, fs := member(h, key, "fact")
	defer release(h, fv)
	if fs != .Ok || !is_text(fv) {
		return
	}
	fname := text_of(fv)
	if n == 2 {
		if fname != "attribute" {
			return
		}
		nv, ns := member(h, key, "name")
		defer release(h, nv)
		if ns == .Ok && is_text(nv) {
			return .Attribute, true, true
		}
		return
	}
	if fk, found := fact_named(fname); found {
		return fk, false, true
	}
	return
}

// Reads the `"name"` field of an attribute fact step `key` (whose `fact_step` returned `is_attr = true`).
// The returned string value is owned by the caller.
@(require_results)
fact_step_attr :: proc(h: ^Heap, key: Value) -> (res: Value, status: Status) {
	return member(h, key, "name")
}

// Whether `key` is a 1-entry object `{"fact": "<unknown>"}` naming an unknown fact.
// Returns the owned string value for the unknown name.
unknown_fact_step :: proc(h: ^Heap, key: Value) -> (name: Value, unknown: bool) {
	if type_of(key) != .Object || length_of(h, key) != 1 {
		return ABSENT, false
	}
	fv, fs := member(h, key, "fact")
	if fs != .Ok || !is_text(fv) {
		release(h, fv)
		return ABSENT, false
	}
	if _, ok := fact_named(text_of(fv)); ok {
		release(h, fv)
		return ABSENT, false
	}
	return fv, true
}

// Raises `unknown fact .@<name>, the facts are ...` on `h`.
fail_unknown_fact :: proc(h: ^Heap, name: string) -> Status {
	return raise_text(h, "unknown fact .@", name, ", the facts are ", FACT_LIST)
}

// Validates that no fact step in `keys` is unknown or appears before the last step.
validate_path_facts :: proc(h: ^Heap, keys: []Value) -> Status {
	for k, i in keys {
		if _, _, is_fact := fact_step(h, k); is_fact {
			if i + 1 < len(keys) {
				return raise_text(h, "A comment step must be the last step of a path")
			}
			continue
		}
		if unk, is_unk := unknown_fact_step(h, k); is_unk {
			defer release(h, unk)
			return fail_unknown_fact(h, text_of(unk))
		}
	}
	return .Ok
}

// Whether `v` may carry any document or overlay facts (fast O(1) guard for materializers).
value_may_have_facts :: #force_inline proc "contextless" (v: Value) -> bool {
	if v.kind == .Overlay {
		if ob := (^Overlay_Block)(v.p); ob != nil && ob.ov != nil {
			if ob.ov.present != {} {
				return true
			}
			if ob.ov.base != nil {
				return ob.ov.base.present != {} || (ob.ov.base.flags & tape.SPELLED_FLAGS) != {}
			}
		}
		return false
	}
	if d, _, from_doc := value_doc_origin(v, allow_synthetic = true); from_doc && d != nil {
		return d.doc.present != {} || (d.doc.flags & tape.SPELLED_FLAGS) != {}
	}
	return false
}

// Reads fact `kind` (or attribute `attr` when `is_attr`) on `v`.
// Sets `h.tainted = true` if `v` belongs to a partial document scanned without facts (`!Partial.facts`).
@(require_results)
fact_read :: proc(h: ^Heap, v: Value, kind: tape.Fact_Kind, attr := "", is_attr := false) -> (res: Value, status: Status) {
	if v.kind == .Overlay {
		return overlay_fact_read(h, v, kind, attr, is_attr)
	}
	d, at, from_doc := value_doc_origin(v, true)
	if !from_doc {
		return NULL, .Ok
	}
	return read_base_node_fact(h, d, at, kind, attr, is_attr)
}

// Reads a fact directly from base document `d` at node `at` without re-entering `ob.ov.by_base` / `overlay_fact_read`.
@(private, require_results)
read_base_node_fact :: proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, kind: tape.Fact_Kind, attr := "", is_attr := false) -> (res: Value, status: Status) {
	doc := &d.doc
	if doc.partial != nil && !doc.partial.facts {
		h.tainted = true
		return NULL, .Ok
	}
	if is_attr {
		return read_attributes(h, d, at, attr, true)
	}
	#partial switch kind {
	case .Comment, .Comment_Inline, .Comment_Foot:
		return read_fact_array(h, doc, at, {kind}, trim_comment = true)
	case .Tag:
		return read_tag(h, doc, at)
	case .Tag_Number:
		if .Tag_Number in doc.present {
			for f in tape.facts_of(doc, at) {
				if f.kind == .Tag_Number {
					return read_tag_number(h, doc, f)
				}
			}
		}
	case .Anchor, .Alias, .Doctype, .Formula, .Merge, .Link:
		if kind in doc.present {
			for f in tape.facts_of(doc, at) {
				if f.kind == kind {
					return text_value(h, string(tape.fact_body(doc, f)))
				}
			}
		}
	case .Template_Syntax:
		if tape.template_syntax(doc, at) {
			return TRUE, .Ok
		}
		if uint(at) < uint(len(doc.nodes)) && doc.nodes[at].kind == .String {
			return FALSE, .Ok
		}
		return NULL, .Ok
	case .Style:
		if style := tape.style(doc, at); style != .None {
			return text_value(h, tape.STYLE_NAMES[style])
		}
	case .Instruction:
		return read_fact_array(h, doc, at, {.Instruction, .Instruction_Foot})
	case .Directive:
		return read_fact_array(h, doc, at, {.Directive})
	case .Attribute:
		return read_attributes(h, d, at, "", false)
	case .Name:
		return read_element_name(h, d, at)
	case .Namespace:
		uri, p := tape.namespace(doc, at, &d.index)
		note_presence(h, p)
		if p == .Found {
			return text_value(h, uri)
		}
	case .Content:
		return read_content(h, doc, at)
	}
	return NULL, .Ok
}

// Validates a fact write (`set_path` / `del_paths` on a fact step) and dispatches to `overlay_write_fact`.
@(require_results)
fact_write :: proc(h: ^Heap, v: Value, kind: tape.Fact_Kind, attr: string, is_attr: bool, nv: Value, overlay_depth := 0) -> (res: Value, status: Status) {
	err_msg := ""
	info, ok := fact_info(kind)
	switch {
	case !ok:
		err_msg = "unknown fact"
	case is_attr:
		if t := type_of(nv); t != .String && t != .Null && t != .Absent {
			err_msg = "an attribute is a string or null"
		}
	case info.class == .Comment:
		valid, vs := valid_comment_value(h, nv)
		if vs != .Ok {
			release(h, v)
			release(h, nv)
			return NULL, vs
		}
		if !valid {
			err_msg = "a comment is a string, an array of strings, or null"
		}
	case info.read_only || info.class != .Property:
		err_msg = "A markup name, namespace, content, instruction, doctype, document marker or merge cannot be written"
	case kind == .Template_Syntax:
		t := type_of(nv)
		if t != .True && t != .False && t != .Null && t != .Absent {
			err_msg = "template_syntax is a boolean or null"
		} else if (t == .True || t == .False) && type_of(v) != .String {
			err_msg = "template_syntax applies only to strings"
		}
	case kind == .Tag_Number:
		t := type_of(nv)
		if t != .Number && t != .Null && t != .Absent {
			err_msg = "a tag number is an integer or null"
		}
	case:
		t := type_of(nv)
		if t != .String && t != .Null && t != .Absent && !(kind == .Tag && t == .Number) {
			err_msg = "a tag, an anchor, an alias, a style or a formula is a string or null, and a tag may be a number"
		}
	}
	if err_msg == "" {
		if v.kind == .Overlay {
			return overlay_write_fact(h, v, kind, attr, is_attr, nv, overlay_depth)
		}
		if d, at, from_doc := value_doc_origin(v, true); from_doc && d != nil {
			ov_v, ov_s := overlay_from_doc_origin(h, d, at, v)
			if ov_s != .Ok {
				release(h, nv)
				return NULL, ov_s
			}
			return overlay_write_fact(h, ov_v, kind, attr, is_attr, nv, 0)
		}
		err_msg = "cannot edit attribute or fact on a missing or restructured node"
	}
	release(h, v)
	release(h, nv)
	return NULL, raise_text(h, err_msg)
}

// Validates and writes a fact, first wrapping any synthetic value in a fresh overlay so constructed
// values can carry facts. `fact_write` itself keeps refusing values that are not already overlays.
@(require_results)
fact_write_any :: proc(h: ^Heap, v: Value, kind: tape.Fact_Kind, attr: string, is_attr: bool, nv: Value, overlay_depth := 0) -> (res: Value, status: Status) {
	if !value_is_synthetic(v) {
		return fact_write(h, v, kind, attr, is_attr, nv, overlay_depth)
	}
	wrapped, ws := overlay_wrap_value(h, v)
	if ws != .Ok {
		release(h, nv)
		return NULL, ws
	}
	return fact_write(h, wrapped, kind, attr, is_attr, nv, overlay_depth)
}

@(private = "file")
valid_comment_value :: proc(h: ^Heap, v: Value) -> (bool, Status) {
	#partial switch type_of(v) {
	case .Null, .Absent, .String:
		return true, .Ok
	case .Array:
		c, s := cursor_open(h, v)
		if s != .Ok {
			return false, s
		}
		defer cursor_close(&c)
		for {
			_, elem, more, ns := cursor_next(h, &c)
			if ns != .Ok {
				return false, ns
			}
			if !more {
				return true, .Ok
			}
			ok := is_text(elem)
			release(h, elem)
			if !ok {
				return false, .Ok
			}
		}
	}
	return false, .Ok
}

@(private = "file")
read_fact_array :: proc(
	h: ^Heap,
	doc: ^tape.Document,
	at: tape.Node_Index,
	kinds: bit_set[tape.Fact_Kind; u32],
	trim_comment := false,
) -> (res: Value, status: Status) {
	if doc.present & kinds == {} {
		return NULL, .Ok
	}
	out := ABSENT
	defer if status != .Ok {
		release(h, out)
	}
	for f in tape.facts_of(doc, at) {
		if f.kind not_in kinds {
			continue
		}
		body := string(tape.fact_body(doc, f))
		if trim_comment {
			if tape.fact_lead(f.spelling) > 0 && len(body) > 0 && body[0] == ' ' {
				body = body[1:]
			}
			if tape.fact_tail(f.spelling) > 0 && len(body) > 0 && body[len(body) - 1] == ' ' {
				body = body[:len(body) - 1]
			}
		}
		if out.kind == .Absent {
			out = make_array(h, 2) or_return
		}
		s := text_value(h, body) or_return
		append_owned(h, &out, s) or_return
	}
	return out if out.kind != .Absent else NULL, .Ok
}

@(private = "file")
read_tag_number :: proc(h: ^Heap, doc: ^tape.Document, f: tape.Fact) -> (res: Value, status: Status) {
	if num, ok := tape.fact_number(doc, f); ok {
		#partial switch num.kind {
		case .Int:
			return int_value(i64(num.bits)), .Ok
		case .Uint:
			if num.bits <= u64(max(i64)) {
				return int_value(i64(num.bits)), .Ok
			}
			return big_from_u64(h, num.bits)
		case .Float:
			return double_value(transmute(f64)num.bits), .Ok
		}
	}
	return NULL, raise_text(h, "tag number out of range")
}

@(private = "file")
read_tag :: proc(h: ^Heap, doc: ^tape.Document, at: tape.Node_Index) -> (res: Value, status: Status) {
	if doc.present & {.Tag, .Tag_Number} != {} {
		for f in tape.facts_of(doc, at) {
			#partial switch f.kind {
			case .Tag_Number:
				return read_tag_number(h, doc, f)
			case .Tag:
				return text_value(h, string(tape.fact_body(doc, f)))
			}
		}
	}
	if date := tape.date_kind(doc, at); date != .None {
		return text_value(h, tape.DATE_NAMES[date])
	}
	return NULL, .Ok
}

@(private)
read_attributes :: proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index, name: string, one: bool) -> (res: Value, status: Status) {
	doc := &d.doc
	if .Attribute not_in doc.present {
		return NULL, .Ok
	}
	out := ABSENT
	defer if status != .Ok {
		release(h, out)
	}
	facts := tape.facts_of(doc, at)
	if len(facts) == 0 {
		return NULL, .Ok
	}
	base_idx := tape.facts_base_index(doc, facts)
	for f, fi in facts {
		if f.kind != .Attribute {
			continue
		}
		kt, vt := tape.attribute(doc, f)
		kv := token_text_value(h, d, kt) or_return
		if one && text_of(kv) != name {
			release(h, kv)
			continue
		}
		val, vs := fact_token_text_value(h, d, vt, base_idx + u32(fi))
		if vs != .Ok {
			release(h, kv)
			return NULL, vs
		}
		if one {
			release(h, kv)
			return val, .Ok
		}
		if out.kind == .Absent {
			if out, status = make_object(h, 4); status != .Ok {
				release(h, kv)
				release(h, val)
				return NULL, status
			}
		} else if has_member(h, out, text_of(kv)) {
			release(h, kv)
			release(h, val)
			continue
		}
		object_put(h, &out, kv, val) or_return
	}
	return out if out.kind != .Absent else NULL, .Ok
}

@(private = "file")
read_element_name :: proc(h: ^Heap, d: ^Doc_Block, at: tape.Node_Index) -> (res: Value, status: Status) {
	doc := &d.doc
	if at == tape.ROOT {
		return NULL, .Ok
	}
	key, ok := tape.element_key(doc, at, &d.index)
	if !ok {
		return NULL, .Ok
	}
	return key_value(h, d, key)
}

@(private = "file")
read_content :: proc(h: ^Heap, doc: ^tape.Document, at: tape.Node_Index) -> (res: Value, status: Status) {
	if doc.partial != nil && node_has_partial(doc, at) {
		h.tainted = true
		return NULL, .Ok
	}
	text, ok := tape.markup_content(doc, at, heap_allocator(h))
	if !ok {
		return NULL, fail_memory(h)
	}
	defer delete(text, heap_allocator(h))
	return text_value(h, text)
}

// Returns the native `tape.Date_Kind` of `v`, checking live document origins first
// (including synthetic documents such as `decode("yaml")`) and falling back to `.Tag` facts.
@(require_results)
value_date_kind :: proc(h: ^Heap, v: Value) -> tape.Date_Kind {
	#partial switch v.kind {
	case .Node:
		d := (^Doc_Block)(v.p)
		if d == nil {
			return .None
		}
		if dk := tape.date_kind(&d.doc, tape.Node_Index(v.n)); dk != .None {
			return dk
		}
		if .Tag not_in d.doc.present {
			return .None
		}
	case .Overlay:
		if ob, eh, en, ok := resolve_overlay(v); ok && ob.ov.base != nil {
			_, has_tag_ov := edit.find_fact_override(ob.ov, eh, .Tag)
			_, has_num_ov := edit.find_fact_override(ob.ov, eh, .Tag_Number)
			if !has_tag_ov && !has_num_ov {
				if bn := edit.node_base_container(en); bn != tape.NO_NODE {
					if dk := tape.date_kind(ob.ov.base, bn); dk != .None {
						return dk
					}
				}
			}
		}
	case:
		if d, at, ok := value_doc_origin(v, allow_synthetic = true); ok && d != nil {
			if dk := tape.date_kind(&d.doc, at); dk != .None {
				return dk
			}
		}
	}
	if !value_may_have_facts(v) {
		return .None
	}
	prev_tainted := h.tainted
	defer if h.tainted && !prev_tainted {
		h.tainted = prev_tainted
	}
	tv, st := fact_read(h, v, .Tag)
	if h.tainted && !prev_tainted {
		if st == .Ok { release(h, tv) }
		return .None
	}
	if st != .Ok {
		clear_error(h)
		return .None
	}
	defer release(h, tv)
	return tape.date_kind_from_tag(text_of(tv)) if is_text(tv) else .None
}

@(private = "file")
overlay_has_explicit_fact :: proc "contextless" (v: Value, kind: tape.Fact_Kind) -> bool {
	if ov, eh, ok := overlay_handle(v); ok {
		fo, fok := edit.find_fact_override(ov, eh, kind)
		return fok && !fo.deleted
	}
	return false
}

@(private = "file")
fact_is_repeated_kind :: proc "contextless" (kind: tape.Fact_Kind) -> bool {
	#partial switch kind {
	case .Comment, .Comment_Inline, .Comment_Foot, .Instruction, .Instruction_Foot, .Directive:
		return true
	}
	return false
}

// Copies all writable facts and attributes from `src` onto a retained copy of `dst` (wrapping `dst` in an overlay
// when needed). Both `dst` and `src` are borrowed; the returned value is owned by the caller.
@(require_results)
fact_copy_all :: proc(h: ^Heap, dst, src: Value) -> (res: Value, status: Status) {
	if dst.kind == .Absent {
		return ABSENT, raise_text(h, "copy_facts value cannot be absent")
	}
	base := retain(dst)
	defer if status != .Ok {
		release(h, base)
	}
	if src.kind == .Absent || !value_may_have_facts(src) {
		return base, .Ok
	}
	for info in FACT_CATALOG {
		if info.read_only || info.kind == .Attribute {
			continue
		}
		val := fact_read(h, src, info.kind) or_return
		if val.kind == .Null || val.kind == .Absent {
			release(h, val)
			continue
		}
		if type_of(val) == .Array && length_of(h, val) == 0 {
			release(h, val)
			continue
		}
		if info.kind == .Template_Syntax {
			if type_of(val) != .True && !overlay_has_explicit_fact(src, .Template_Syntax) {
				release(h, val)
				continue
			}
			if type_of(val) == .False && type_of(base) != .String {
				release(h, val)
				continue
			}
		}
		nb, nst := fact_write_any(h, base, info.kind, "", false, val)
		if nst != .Ok {
			base = ABSENT
			return NULL, nst
		}
		base = nb
	}
	attrs := fact_read(h, src, .Attribute) or_return
	defer release(h, attrs)
	if type_of(attrs) == .Object {
		for e in entries_of(attrs) {
			nb, nst := fact_write_any(h, base, .Attribute, text_of(e.key), true, retain(e.value))
			if nst != .Ok {
				base = ABSENT
				return NULL, nst
			}
			base = nb
		}
	}
	return base, .Ok
}

// Lists the facts attached to `v` as an array of `{kind, name?, value}` objects, omitting synthesized defaults
// (`template_syntax: false` unless explicitly set on an overlay) and non-markup `@name`/`@content`.
@(require_results)
fact_entries :: proc(h: ^Heap, v: Value, steps: ^Step_Budget = nil) -> (res: Value, status: Status) {
	is_markup := false
	if doc, _, dok := value_origin_doc(v); dok && doc != nil && doc.format != nil && .Attribute in doc.format.facts {
		is_markup = true
	} else if v.kind == .Overlay {
		if ob := (^Overlay_Block)(v.p); ob != nil && ob.doc_block != nil && ob.doc_block.doc.format != nil && .Attribute in ob.doc_block.doc.format.facts {
			is_markup = true
		}
	}
	if !value_may_have_facts(v) && !is_markup {
		return make_array(h, 0)
	}
	out := make_array(h, 0) or_return
	defer if status != .Ok {
		release(h, out)
	}

	make_rec :: proc(h: ^Heap, kind_name: string, attr_key: Value, has_attr: bool, val: Value) -> (rec: Value, st: Status) {
		n := 3 if has_attr else 2
		o, ost := make_object(h, n)
		if ost != .Ok {
			if has_attr { release(h, attr_key) }
			release(h, val)
			return NULL, ost
		}
		if ps := object_put_fresh(h, &o, text_borrowed("kind"), text_borrowed(kind_name)); ps != .Ok {
			if has_attr { release(h, attr_key) }
			release(h, val)
			release(h, o)
			return NULL, ps
		}
		if has_attr {
			if ps := object_put_fresh(h, &o, text_borrowed("name"), attr_key); ps != .Ok {
				release(h, val)
				release(h, o)
				return NULL, ps
			}
		}
		if ps := object_put_fresh(h, &o, text_borrowed("value"), val); ps != .Ok {
			release(h, o)
			return NULL, ps
		}
		return o, .Ok
	}

	for info in FACT_CATALOG {
		if (info.kind == .Name || info.kind == .Content) && !is_markup && !overlay_has_explicit_fact(v, info.kind) {
			continue
		}
		val := fact_read(h, v, info.kind) or_return
		if val.kind == .Null || val.kind == .Absent {
			release(h, val)
			continue
		}
		if info.kind == .Template_Syntax && type_of(val) != .True && !overlay_has_explicit_fact(v, .Template_Syntax) {
			release(h, val)
			continue
		}
		if info.kind == .Attribute {
			if type_of(val) == .Object {
				for e in entries_of(val) {
					if sst := step_budget_charge(h, steps, .None); sst != .Ok {
						release(h, val)
						return NULL, sst
					}
					arec, arst := make_rec(h, "attribute", retain(e.key), true, retain(e.value))
					if arst != .Ok {
						release(h, val)
						return NULL, arst
					}
					if ap := append_owned(h, &out, arec); ap != .Ok {
						release(h, val)
						return NULL, ap
					}
				}
			}
			release(h, val)
			continue
		}
		if fact_is_repeated_kind(info.kind) && type_of(val) == .Array {
			n := length_of(h, val)
			for i in 0 ..< n {
				if sst := step_budget_charge(h, steps, .None); sst != .Ok {
					release(h, val)
					return NULL, sst
				}
				elem, est := element(h, val, i)
				if est != .Ok {
					release(h, val)
					return NULL, est
				}
				rec, rst := make_rec(h, info.name, ABSENT, false, elem)
				if rst != .Ok {
					release(h, val)
					return NULL, rst
				}
				if ap := append_owned(h, &out, rec); ap != .Ok {
					release(h, val)
					return NULL, ap
				}
			}
			release(h, val)
			continue
		}
		rec := make_rec(h, info.name, ABSENT, false, val) or_return
		append_owned(h, &out, rec) or_return
	}
	return out, .Ok
}
