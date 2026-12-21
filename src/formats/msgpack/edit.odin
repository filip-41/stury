package msgpack

import "base:runtime"
import "core:strconv"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/binary"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Byte-preserving MessagePack overlay editing over `binary.commit` (`edit_init`, `edit_destroy`, `commit`,
// `commit_document`), supporting `.Tag` overrides (`-128..127` / `"datetime"`), `.Bytes`, `.Raw`,
// `.Base_Ref`, structural deltas, reorder validation, cross-spec `.Compact` upgrades, and incremental splicing.

Overlay :: edit.Overlay

edit_init :: edit.init
edit_destroy :: edit.destroy

commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (
	res: edit.Commit_Result,
	err: edit.Error,
) {
	resolved := edit.resolve_spec(ov, spec, opts, ID) or_return
	same_family := ov != nil && ov.base != nil && read_as_msgpack(ov.base)
	ctx := Edit_Ctx {
		spec      = resolved,
		budget    = opts.budget,
		allocator = allocator,
	}
	bflags := binary.Compose_Flags{.No_Prefix_Tags}
	if same_family {
		bflags += {.Same_Family}
	}
	if resolved == .Compact {
		bflags += {.Strict}
	}
	bspec := binary.Compose_Spec {
		target       = as(resolved),
		flags        = bflags,
		head_len     = msgpack_head_len,
		put_head     = msgpack_put_head,
		put_key      = msgpack_put_key,
		put_base_key = msgpack_put_base_key,
		emit_tags    = msgpack_check_container_tags,
		spell_value  = msgpack_spell_value,
		validate     = edit_validate_cb,
		data         = &ctx,
	}
	return binary.commit(ov, &bspec, opts, allocator)
}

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
	resolved := edit.resolve_spec(ov, spec, opts, ID) or_return
	res = commit(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}) or_return
	return doc, res, nil
}

@(private = "file")
Edit_Ctx :: struct {
	spec:      Spec,
	budget:    tape.Budget,
	allocator: runtime.Allocator,
}

@(private = "file")
Tag_Edit :: enum u8 {
	Keep,
	Delete,
	Ext_Int,
}

@(private = "file")
edit_validate_cb :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cc := (^Edit_Ctx)(data)
	return validate(src, cc.spec, {budget = cc.budget}, allocator)
}

@(private = "file")
msgpack_head_len :: proc "contextless" (src: []u8, at: u64) -> u64 {
	if at >= u64(len(src)) {
		return 0
	}
	return u64(container_head_len(src[at]))
}

@(private = "file")
msgpack_put_head :: proc(data: rawptr, is_obj: bool, count: u64, dst: ^[dynamic]u8) -> edit.Error {
	_ = data
	if count > u64(max(u32)) {
		return edit.refuse(.Unspellable_Value, "container exceeds MessagePack max count")
	}
	buf: [5]u8 = ---
	k := encode_container_head(&buf[0], is_obj, u32(count))
	append(dst, ..buf[:k]) or_return
	return nil
}

@(private = "file")
msgpack_put_key :: proc(data: rawptr, key: string, node: tape.Node_Index, dst: ^[dynamic]u8) -> edit.Error {
	_, _ = data, node
	return append_msgpack_str(dst, key)
}

@(private = "file")
drop_foreign_facts :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, drop_tags: bool, dropped: ^tape.Facts) {
	if read_as_msgpack(doc) {
		return
	}
	for f in tape.facts_of(doc, at) {
		if drop_tags || (f.kind != .Tag && f.kind != .Tag_Number) {
			dropped^ += {f.kind}
		}
	}
	if drop_tags && tape.date_kind(doc, at) != .None {
		dropped^ += {.Tag}
	}
}

@(private = "file")
msgpack_check_container_tags :: proc(
	data: rawptr,
	doc: ^tape.Document,
	n: ^edit.Edit_Node,
	base_c: tape.Node_Index,
	tags_lo, item_lo: u64,
	dropped: ^tape.Facts,
	dst: ^[dynamic]u8,
) -> edit.Error {
	_, _, _, _ = data, tags_lo, item_lo, dst
	tag_mode, _ := parse_tag_override(dropped, n) or_return
	if tag_mode == .Ext_Int {
		return edit.refuse(.Fact_No_Place, "MessagePack ext tag cannot wrap containers")
	}
	if base_c != tape.NO_NODE {
		drop_foreign_facts(doc, base_c, tag_mode != .Delete, dropped)
	}
	return nil
}

@(private = "file")
msgpack_put_base_key :: proc(data: rawptr, doc: ^tape.Document, base_key: tape.Node_Index, dropped: ^tape.Facts, dst: ^[dynamic]u8) -> edit.Error {
	cc := (^Edit_Ctx)(data)
	bnode := doc.nodes[base_key]
	drop_foreign_facts(doc, base_key, true, dropped)
	#partial switch bnode.kind {
	case .Number:
		num, ok := tape.node_number(doc, base_key)
		if !ok || (num.kind != .Int && num.kind != .Uint) {
			return edit.refuse(.Unspellable_Value, "unsupported MessagePack map key number")
		}
		put_compact_number_bytes(dst, num) or_return
		return nil
	case .Bytes:
		return append_msgpack_bin(dst, tape.span_bytes(doc, bnode.lo, bnode.n))
	case .String, .Plain:
		tk := edit.decode_node_text_tmp(doc, base_key, cc.allocator) or_return
		defer edit.free_tmp_text(tk, cc.allocator)
		return append_msgpack_str(dst, tk.text)
	}
	return edit.refuse(.Unspellable_Value, "unsupported MessagePack map key kind")
}

@(private = "file")
spell_base_or_verbatim :: proc(doc: ^tape.Document, spec: Spec, at: tape.Node_Index, verbatim_ok: bool, dropped: ^tape.Facts, allocator: runtime.Allocator, dst: ^[dynamic]u8) -> edit.Error {
	if verbatim_ok {
		tlo, _, ihi := binary.item_span(doc, at)
		append(dst, ..doc.src[tlo:ihi]) or_return
		return nil
	}
	return write_base_subtree(doc, spec, at, dropped, allocator, dst)
}

@(private = "file")
msgpack_spell_value :: proc(
	data: rawptr,
	ov: ^Overlay,
	h: edit.Handle,
	base_node: tape.Node_Index,
	verbatim_ok: bool,
	dropped: ^tape.Facts,
	dst: ^[dynamic]u8,
) -> edit.Error {
	cc := (^Edit_Ctx)(data)
	doc := ov.base
	if h == edit.NO_HANDLE {
		return spell_base_or_verbatim(doc, cc.spec, base_node, verbatim_ok, dropped, cc.allocator, dst)
	}
	n, ok := edit.get_node(ov, h)
	if !ok {
		return edit.refuse(.Bad_Handle, "invalid overlay handle")
	}
	if !n.has_edits && n.base != tape.NO_NODE && n.base_ref == tape.NO_NODE {
		return spell_base_or_verbatim(doc, cc.spec, n.base, verbatim_ok, dropped, cc.allocator, dst)
	}
	if base_node != tape.NO_NODE && n.state != .Replaced {
		// Fact-only edit on a base leaf.
		tag_mode, ext_type := parse_tag_override(dropped, n) or_return
		if tag_mode == .Keep {
			return spell_base_or_verbatim(doc, cc.spec, base_node, verbatim_ok, dropped, cc.allocator, dst)
		}
		drop_foreign_facts(doc, base_node, false, dropped)
		return apply_tag_on_base_leaf(doc, cc.spec, base_node, tag_mode, ext_type, dropped, cc.allocator, dst)
	}
	if n.val.kind == .Base_Ref {
		tag_mode, ext_type := parse_tag_override(dropped, n) or_return
		if tag_mode == .Keep {
			return spell_base_or_verbatim(doc, cc.spec, n.val.base_ref, verbatim_ok, dropped, cc.allocator, dst)
		}
		if tag_mode == .Ext_Int && doc.nodes[n.val.base_ref].kind >= .Array {
			return edit.refuse(.Fact_No_Place, "MessagePack ext tag cannot wrap containers")
		}
		drop_foreign_facts(doc, n.val.base_ref, false, dropped)
		return apply_tag_on_base_leaf(doc, cc.spec, n.val.base_ref, tag_mode, ext_type, dropped, cc.allocator, dst)
	}
	return emit_scalar_node(n, dropped, dst)
}

@(private)
is_datetime_tag_name :: proc "contextless" (name: string) -> bool {
	return name == "datetime" || tape.is_yaml_timestamp_tag(name)
}

@(private = "file")
parse_tag_override :: proc(dropped: ^tape.Facts, n: ^edit.Edit_Node) -> (mode: Tag_Edit, ext_type: i8, err: edit.Error) {
	has_num, has_tag := false, false
	num_fo, tag_fo: edit.Fact_Override
	for f in n.facts {
		#partial switch f.kind {
		case .Tag_Number:
			has_num = true
			num_fo = f
		case .Tag:
			has_tag = true
			tag_fo = f
		case:
			if !f.deleted {
				dropped^ += {f.kind}
			}
		}
	}
	if has_num && !num_fo.deleted {
		if has_tag && !tag_fo.deleted {
			dropped^ += {.Tag}
		}
		if num_fo.number < -128 || num_fo.number > 127 {
			return .Keep, 0, edit.refuse(.Fact_No_Place, "MessagePack ext type must fit signed i8 (-128..127)")
		}
		return .Ext_Int, i8(num_fo.number), nil
	}
	if has_tag && !tag_fo.deleted {
		if len(tag_fo.values) != 1 {
			return .Keep, 0, edit.refuse(.Fact_No_Place, "MessagePack tag must be a single ext type (-128..127) or datetime")
		}
		v := tag_fo.values[0]
		if is_datetime_tag_name(v) {
			return .Ext_Int, -1, nil
		}
		parsed, pok := strconv.parse_i64_maybe_prefixed(v)
		if !pok || parsed < -128 || parsed > 127 {
			return .Keep, 0, edit.refuse(.Fact_No_Place, "MessagePack ext type must be an integer in -128..127 or datetime")
		}
		return .Ext_Int, i8(parsed), nil
	}
	if (has_num && num_fo.deleted) || (has_tag && tag_fo.deleted) {
		return .Delete, 0, nil
	}
	return .Keep, 0, nil
}

@(private = "file")
write_base_subtree :: proc(doc: ^tape.Document, spec: Spec, at: tape.Node_Index, dropped: ^tape.Facts, allocator: runtime.Allocator, dst: ^[dynamic]u8) -> edit.Error {
	encoded, wdrop, werr := write(doc, spec, {node = at}, allocator)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be encoded in MessagePack", "MessagePack write failed")
	}
	defer delete(encoded, allocator)
	dropped^ += wdrop
	append(dst, ..encoded) or_return
	return nil
}

@(private = "file")
append_msgpack_str :: proc(dst: ^[dynamic]u8, s: string) -> edit.Error {
	if !kernel.utf8_valid(transmute([]u8)s) || u64(len(s)) > u64(max(u32)) {
		return edit.refuse(.Unspellable_Value, "invalid UTF-8 or oversized string")
	}
	buf: [5]u8 = ---
	k := encode_str_head(&buf[0], u32(len(s)))
	append(dst, ..buf[:k]) or_return
	append(dst, s) or_return
	return nil
}

@(private = "file")
append_msgpack_bin :: proc(dst: ^[dynamic]u8, raw: []u8) -> edit.Error {
	if u64(len(raw)) > u64(max(u32)) {
		return edit.refuse(.Unspellable_Value, "oversized binary payload")
	}
	buf: [5]u8 = ---
	k := encode_bin_head(&buf[0], u32(len(raw)))
	append(dst, ..buf[:k]) or_return
	append(dst, ..raw) or_return
	return nil
}

@(private = "file")
append_msgpack_ext :: proc(dst: ^[dynamic]u8, ext_type: i8, raw: []u8) -> edit.Error {
	if u64(len(raw)) > u64(max(u32)) {
		return edit.refuse(.Unspellable_Value, "oversized ext payload")
	}
	buf: [6]u8 = ---
	k := encode_ext_head(&buf[0], ext_type, u32(len(raw)))
	append(dst, ..buf[:k]) or_return
	append(dst, ..raw) or_return
	return nil
}

@(private = "file")
append_msgpack_timestamp :: proc(dst: ^[dynamic]u8, sec: i64, nsec: u32) -> runtime.Allocator_Error {
	buf: [15]u8 = ---
	total := encode_timestamp(&buf[0], sec, nsec)
	_, err := append(dst, ..buf[:total])
	return err
}

@(private = "file")
append_mp_timestamp_text :: proc(dst: ^[dynamic]u8, text: string) -> edit.Error {
	sec, nsec, tok := spell.date_time_utc(text)
	if !tok {
		return edit.refuse(.Fact_No_Place, "MessagePack datetime tag requires RFC 3339 date-time string")
	}
	append_msgpack_timestamp(dst, sec, nsec) or_return
	return nil
}

@(private = "file")
append_mp_timestamp_bytes :: proc(dst: ^[dynamic]u8, raw: []u8) -> edit.Error {
	sec, nsec, tok := timestamp_decode(raw)
	if !tok {
		return edit.refuse(.Fact_No_Place, "MessagePack timestamp requires 4/8/12-byte payload")
	}
	append_msgpack_timestamp(dst, sec, nsec) or_return
	return nil
}

@(private = "file")
emit_scalar_node :: proc(n: ^edit.Edit_Node, dropped: ^tape.Facts, dst: ^[dynamic]u8) -> edit.Error {
	tag_mode, ext_type := parse_tag_override(dropped, n) or_return
	tagged := tag_mode == .Ext_Int
	#partial switch n.val.kind {
	case .Null, .False, .True:
		if tagged {
			return edit.refuse(.Fact_No_Place, "cannot apply MessagePack ext tag to null/boolean")
		}
		b := u8(0xc0) if n.val.kind == .Null else (u8(0xc2) if n.val.kind == .False else u8(0xc3))
		append(dst, b) or_return
	case .Int, .Uint, .Float, .Number_Text:
		if tagged {
			return edit.refuse(.Fact_No_Place, "cannot apply MessagePack ext tag to number")
		}
		num: spell.Number
		#partial switch n.val.kind {
		case .Int:   num = {u64(n.val.i), .Int}
		case .Uint:  num = {n.val.u, .Uint}
		case .Float: num = {transmute(u64)n.val.f, .Float}
		case .Number_Text:
			ok: bool
			num, ok = parse_token_number(n.val.text)
			if !ok {
				return edit.refuse(.Unspellable_Value, "number cannot be represented in MessagePack")
			}
		}
		put_compact_number_bytes(dst, num) or_return
	case .String:
		if tagged && ext_type == -1 {
			return append_mp_timestamp_text(dst, n.val.text)
		}
		if tagged {
			return edit.refuse(.Fact_No_Place, "MessagePack non-timestamp ext tag applies to Bytes values")
		}
		append_msgpack_str(dst, n.val.text) or_return
	case .Bytes:
		if tagged && ext_type == -1 {
			return append_mp_timestamp_bytes(dst, n.val.raw)
		}
		if tagged {
			return append_msgpack_ext(dst, ext_type, n.val.raw)
		}
		return append_msgpack_bin(dst, n.val.raw)
	case .Raw:
		append(dst, n.val.text) or_return
	case:
		return edit.refuse(.Unspellable_Value, "unsupported edit value kind")
	}
	return nil
}

@(private = "file")
base_bytes_tmp :: proc(doc: ^tape.Document, at: tape.Node_Index, allocator: runtime.Allocator) -> (tk: edit.Tmp_Text, err: edit.Error) {
	bnode := doc.nodes[at]
	if !read_as_msgpack(doc) && bnode.spelling & tape.SPELLING_DECODE != 0 {
		tk = edit.decode_node_text_tmp(doc, at, allocator) or_return
		return tk, nil
	}
	return edit.Tmp_Text{text = string(tape.span_bytes(doc, bnode.lo, bnode.n))}, nil
}

@(private = "file")
apply_tag_on_base_leaf :: proc(
	doc: ^tape.Document,
	spec: Spec,
	base_idx: tape.Node_Index,
	mode: Tag_Edit,
	ext_type: i8,
	dropped: ^tape.Facts,
	allocator: runtime.Allocator,
	dst: ^[dynamic]u8,
) -> edit.Error {
	bnode := doc.nodes[base_idx]
	switch mode {
	case .Keep:
		return write_base_subtree(doc, spec, base_idx, dropped, allocator, dst)
	case .Delete:
		#partial switch bnode.kind {
		case .Number:
			num, nok := tape.node_number(doc, base_idx)
			if !nok || num.kind == .Wide {
				return edit.refuse(.Unspellable_Value, "value cannot be encoded in MessagePack")
			}
			put_compact_number_bytes(dst, num) or_return
			return nil
		case .Bytes:
			tk := base_bytes_tmp(doc, base_idx, allocator) or_return
			defer edit.free_tmp_text(tk, allocator)
			return append_msgpack_bin(dst, transmute([]u8)tk.text)
		case .String, .Plain:
			tk := edit.decode_node_text_tmp(doc, base_idx, allocator) or_return
			defer edit.free_tmp_text(tk, allocator)
			return append_msgpack_str(dst, tk.text)
		}
		return write_base_subtree(doc, spec, base_idx, dropped, allocator, dst)
	case .Ext_Int:
		if ext_type == -1 {
			if bnode.kind == .Bytes {
				tk := base_bytes_tmp(doc, base_idx, allocator) or_return
				defer edit.free_tmp_text(tk, allocator)
				return append_mp_timestamp_bytes(dst, transmute([]u8)tk.text)
			}
			if bnode.kind == .String || bnode.kind == .Plain {
				tk := edit.decode_node_text_tmp(doc, base_idx, allocator) or_return
				defer edit.free_tmp_text(tk, allocator)
				return append_mp_timestamp_text(dst, tk.text)
			}
			return edit.refuse(.Fact_No_Place, "cannot apply MessagePack timestamp tag to this value")
		}
		if bnode.kind != .Bytes {
			return edit.refuse(.Fact_No_Place, "MessagePack ext tag applies to Bytes values")
		}
		tk := base_bytes_tmp(doc, base_idx, allocator) or_return
		defer edit.free_tmp_text(tk, allocator)
		return append_msgpack_ext(dst, ext_type, transmute([]u8)tk.text)
	}
	return nil
}

// Parses a number text into a `spell.Number`, accepting `spell.number_nonfinite` spellings
// alongside finite JSON numbers within 64-bit integer or IEEE binary64 range.
@(private = "file")
parse_token_number :: proc "contextless" (text: string) -> (spell.Number, bool) {
	if nf, ok := spell.number_nonfinite(text); ok {
		return nf, true
	}
	if !tape.is_json_number(transmute([]u8)text) {
		return {}, false
	}
	num, ok := spell.number_strict(transmute([]u8)text, 0, u64(len(text)))
	if !ok || num.kind == .Wide {
		return {}, false
	}
	return num, true
}
